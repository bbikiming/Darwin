//! `forge-mcp-synth` — Motion Synthesis MCP server (stdio JSON-RPC).
//!
//! 클라이언트 (Claude / agent) 가 stdin 으로 JSON-RPC 요청을 보내면 stdout 으로
//! 응답을 줍니다. 로그는 stderr.
//!
//! 환경 변수:
//! - `FORGE_MOTION_BIN` — `motion_4096.bin` 경로 (없으면 workspace 기본).
//! - `FORGE_MCP_ALLOW_SINGLE_FOOT=1` — V4 정적 안정성 proxy 를 단일발 지지로 완화.
//! - `FORGE_MCP_CONFIRM_HIGH_RISK=1` — HighRisk 페이지 commit 을 운영자가 확인.
//!
//! 두 스위치는 기본 꺼짐이고 **호출 모델이 도구 인자로 켤 수 없다** — 서버를 띄우는
//! 사람만 정한다.

use std::io::{self, BufRead, Write};

use forge_mcp_synth::{handle_line, Engine};

fn main() -> anyhow::Result<()> {
    let engine = Engine::new_default();
    if engine.bin_exists() {
        eprintln!(
            "forge-mcp-synth: bin = {:?}",
            engine.bin_path.as_ref().unwrap()
        );
    } else {
        eprintln!("forge-mcp-synth: WARN — no motion_4096.bin found; library tools will error");
    }
    // 완화 스위치가 켜져 있으면 조용히 넘어가지 않는다 — 운영자가 로그에서 본다.
    if engine.policy.single_foot_ok || engine.policy.confirm_high_risk {
        eprintln!(
            "forge-mcp-synth: WARN — relaxed policy: single_foot_ok={} confirm_high_risk={}",
            engine.policy.single_foot_ok, engine.policy.confirm_high_risk
        );
    }

    let stdin = io::stdin();
    let mut stdout = io::stdout().lock();

    for line_res in stdin.lock().lines() {
        let line = match line_res {
            Ok(l) => l,
            Err(e) => {
                eprintln!("stdin read error: {e}");
                break;
            }
        };
        if let Some(resp) = handle_line(&line, &engine) {
            writeln!(stdout, "{resp}")?;
            stdout.flush()?;
        }
    }
    Ok(())
}
