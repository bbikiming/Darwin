//! 안전 게이트 — 토크 ramp · 자가 충돌 검사 · 위험 모션 분류 · 송신 게이트.
//!
//! Phase A: 토크 ramp만. Phase B에서 self_collision + catalog 분류 추가.
//! Phase 0 (A02): [`gate`] — 저작 모션의 단일 송신·커밋 게이트.

pub mod gate;
pub mod self_collision;
pub mod torque_ramp;

pub use gate::{
    gate_motion, gate_page, GateError, GateFinding, GateOptions, GatePageReport, GateReport,
    GateRule, GateSeverity, GateVerdict,
};
pub use self_collision::{check_page, check_step, CollisionError};
pub use torque_ramp::{TorqueRampProfile, TorqueRamper};
