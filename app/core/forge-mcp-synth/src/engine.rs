//! 라이브러리 + 합성 엔진 상태 — MCP 호출 사이에 공유.
//!
//! `motion_4096.bin` 을 lazy load 해서 in-memory 캐시. `commit` 시점에는 실제
//! 파일 시스템 write.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use forge_core::synth::library::PageLibrary;

/// 서버 측 안전 스위치 — **호출 모델(LLM)이 인자로 바꿀 수 없다.**
///
/// 종전에는 `single_foot_ok` 가 `validate` / `commit` 의 호출 인자였다. 검사를
/// 받는 쪽이 검사를 끄는 스위치를 쥐고 있었던 셈이다. 이제는 서버를 띄우는
/// 사람이 환경변수로만 켤 수 있고, 기본은 전부 꺼짐이다.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ServerPolicy {
    /// V4 정적 안정성 proxy 를 단일발 지지로 완화. `FORGE_MCP_ALLOW_SINGLE_FOOT=1`.
    pub single_foot_ok: bool,
    /// HighRisk 페이지의 commit 을 운영자가 미리 확인했다. `FORGE_MCP_CONFIRM_HIGH_RISK=1`.
    pub confirm_high_risk: bool,
}

impl ServerPolicy {
    /// V4 완화 스위치 환경변수.
    pub const ENV_ALLOW_SINGLE_FOOT: &'static str = "FORGE_MCP_ALLOW_SINGLE_FOOT";
    /// HighRisk commit 확인 스위치 환경변수.
    pub const ENV_CONFIRM_HIGH_RISK: &'static str = "FORGE_MCP_CONFIRM_HIGH_RISK";

    /// 프로세스 환경에서 읽는다.
    pub fn from_env() -> Self {
        Self::from_lookup(|key| std::env::var(key).ok())
    }

    /// 조회 함수에서 읽는다 — 테스트가 프로세스 환경을 건드리지 않게.
    ///
    /// 정확히 `"1"` 또는 `"true"` (대소문자 무시) 일 때만 켠다. 빈 값·오타·`"0"`
    /// 은 모두 꺼짐이다.
    pub fn from_lookup(lookup: impl Fn(&str) -> Option<String>) -> Self {
        let on = |key: &str| {
            lookup(key)
                .map(|v| {
                    let v = v.trim();
                    v == "1" || v.eq_ignore_ascii_case("true")
                })
                .unwrap_or(false)
        };
        Self {
            single_foot_ok: on(Self::ENV_ALLOW_SINGLE_FOOT),
            confirm_high_risk: on(Self::ENV_CONFIRM_HIGH_RISK),
        }
    }
}

/// 합성 엔진 — `PageLibrary` 캐시.
pub struct Engine {
    /// `motion_4096.bin` 경로. None 이면 in-memory only (테스트용).
    pub bin_path: Option<PathBuf>,
    /// 서버 측 안전 스위치. 기본 전부 꺼짐.
    pub policy: ServerPolicy,
    library: Mutex<Option<PageLibrary>>,
}

impl Engine {
    /// 기본 엔진 — `FORGE_MOTION_BIN` env 또는 workspace 기본 경로 사용.
    pub fn new_default() -> Self {
        let bin_path = std::env::var("FORGE_MOTION_BIN")
            .ok()
            .map(PathBuf::from)
            .or_else(|| {
                let mut p = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
                p.push("../../../research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin");
                if p.exists() {
                    Some(p)
                } else {
                    None
                }
            });
        Self {
            bin_path,
            policy: ServerPolicy::from_env(),
            library: Mutex::new(None),
        }
    }

    /// 명시적 bin 경로로 엔진 생성. 정책은 기본(전부 꺼짐).
    pub fn new_with_bin(path: impl Into<PathBuf>) -> Self {
        Self {
            bin_path: Some(path.into()),
            policy: ServerPolicy::default(),
            library: Mutex::new(None),
        }
    }

    /// 테스트용 — bin 파일 없이 빈 라이브러리. 정책은 기본(전부 꺼짐).
    pub fn new_in_memory() -> Self {
        Self {
            bin_path: None,
            policy: ServerPolicy::default(),
            library: Mutex::new(Some(PageLibrary::new())),
        }
    }

    /// 정책을 바꾼 엔진 — 서버 운영자 설정을 흉내 내는 테스트용.
    pub fn with_policy(mut self, policy: ServerPolicy) -> Self {
        self.policy = policy;
        self
    }

    /// 라이브러리 lazy load + 캐시.
    ///
    /// `with_library(|lib| ...)` 패턴으로 호출 — `MutexGuard` 라이프타임을
    /// 호출자에 노출하지 않고 closure 안에서만 빌림.
    pub fn with_library<R>(&self, f: impl FnOnce(&PageLibrary) -> R) -> Result<R, EngineError> {
        let mut guard = self.library.lock().map_err(|_| EngineError::Poisoned)?;
        if guard.is_none() {
            let path = self.bin_path.as_ref().ok_or(EngineError::NoBinConfigured)?;
            if !path.exists() {
                return Err(EngineError::BinNotFound(path.clone()));
            }
            let lib = PageLibrary::from_official_bin(path)
                .map_err(|e| EngineError::LoadFailed(e.to_string()))?;
            *guard = Some(lib);
        }
        let lib = guard.as_ref().expect("loaded above");
        Ok(f(lib))
    }

    /// 라이브러리 강제 reload — 디스크 변경 후 호출.
    pub fn reload(&self) -> Result<(), EngineError> {
        let mut guard = self.library.lock().map_err(|_| EngineError::Poisoned)?;
        *guard = None;
        Ok(())
    }

    /// `bin_path` 가 존재하는지 확인.
    pub fn bin_exists(&self) -> bool {
        self.bin_path.as_ref().map(|p| p.exists()).unwrap_or(false)
    }
}

/// 엔진 동작 에러.
#[derive(Debug, thiserror::Error)]
pub enum EngineError {
    /// `bin_path` 가 설정되지 않음 (in-memory mode 인데 라이브러리 요청).
    #[error("bin path not configured")]
    NoBinConfigured,
    /// 설정된 bin 파일이 존재하지 않음.
    #[error("motion_4096.bin not found at {0:?}")]
    BinNotFound(PathBuf),
    /// 라이브러리 로드 실패.
    #[error("failed to load library: {0}")]
    LoadFailed(String),
    /// Mutex 가 다른 thread 의 panic 으로 poisoned.
    #[error("internal lock poisoned")]
    Poisoned,
    /// 파일 시스템 I/O 에러.
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
}

/// `commit` 시 백업 sidecar 파일 경로 생성.
pub fn backup_path(bin: &Path) -> PathBuf {
    use std::time::{SystemTime, UNIX_EPOCH};
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    bin.with_extension(format!("bin.{secs}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn in_memory_engine_has_empty_library() {
        let e = Engine::new_in_memory();
        let count = e.with_library(|lib| lib.len()).expect("lib");
        assert_eq!(count, 0);
    }

    #[test]
    fn missing_bin_returns_error() {
        let e = Engine::new_with_bin("/nonexistent/path/motion.bin");
        let err = e.with_library(|_| ()).expect_err("should error");
        assert!(matches!(err, EngineError::BinNotFound(_)));
    }

    #[test]
    fn no_bin_configured_returns_error() {
        let e = Engine {
            bin_path: None,
            policy: ServerPolicy::default(),
            library: Mutex::new(None),
        };
        let err = e.with_library(|_| ()).expect_err("should error");
        assert!(matches!(err, EngineError::NoBinConfigured));
    }

    #[test]
    fn server_policy_is_off_unless_explicitly_enabled() {
        assert_eq!(ServerPolicy::from_lookup(|_| None), ServerPolicy::default());
        assert!(!ServerPolicy::default().single_foot_ok);
        assert!(!ServerPolicy::default().confirm_high_risk);
        // 오타·빈 값·"0" 은 꺼짐.
        for junk in ["", "0", "yes", "on", "ture"] {
            let p = ServerPolicy::from_lookup(|_| Some(junk.to_string()));
            assert_eq!(p, ServerPolicy::default(), "value {junk:?} must not enable");
        }
        let p = ServerPolicy::from_lookup(|k| {
            (k == ServerPolicy::ENV_ALLOW_SINGLE_FOOT).then(|| "1".to_string())
        });
        assert!(p.single_foot_ok && !p.confirm_high_risk);
        let p = ServerPolicy::from_lookup(|k| {
            (k == ServerPolicy::ENV_CONFIRM_HIGH_RISK).then(|| " TRUE ".to_string())
        });
        assert!(!p.single_foot_ok && p.confirm_high_risk);
    }

    #[test]
    fn explicit_engines_start_with_everything_off() {
        assert_eq!(Engine::new_in_memory().policy, ServerPolicy::default());
        assert_eq!(Engine::new_with_bin("/x").policy, ServerPolicy::default());
    }

    #[test]
    fn backup_path_appends_timestamp_extension() {
        let p = Path::new("/data/motion_4096.bin");
        let b = backup_path(p);
        let s = b.to_string_lossy();
        // 원본 파일명에 timestamp suffix 가 붙어야 함.
        assert!(s.starts_with("/data/motion_4096.bin."), "got {s}");
        // suffix 가 숫자 (epoch secs).
        let suffix = s.rsplit('.').next().unwrap();
        assert!(
            suffix.chars().all(|c| c.is_ascii_digit()),
            "suffix '{suffix}' should be numeric"
        );
    }
}
