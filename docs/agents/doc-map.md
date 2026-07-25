# 문서 코퍼스 지도

> **용도**: 무엇을 읽고 무엇을 건너뛸지 판단한다. 이 리포는 수개월치 문서가 누적돼
> 있고 서로 모순되는 것이 있다. 분류 없이 grep 하면 컨텍스트가 먼저 소진된다.
>
> 최종 갱신 2026-07-25. 경로 접두사: `gen2:` = `Darwin-gen2-wireless`, `Darwin:` = `Darwin`.

## 한 줄 결론

**OP2 데모 문서의 정본은 `Darwin-gen2-wireless` 다.** `Darwin` 쪽은 GP/TinyWave 리서치와
2026-07 신규 설계 3건에 대해서만 정본이다. 두 트리의 공유 문서 298개 중 **6개만 다르고**,
그중 5개는 gen2 가 최신이다.

## 처음 읽어야 할 5개 (순서대로)

| # | 문서 | 왜 |
|---|---|---|
| 1 | `gen2:docs/reports/2026-07-25-anbernic-demo-enhancement.md` | **가장 최신 실기 상태**. 헤드 50°·속도 150%·D-패드 롱프레스 표정모션 |
| 2 | `gen2:docs/design/anbernic-control-current.md` | 현행 조종계 SSOT. 단 **§0 배포현황 표는 stale** — 1번이 반증한다 |
| 3 | `Darwin:docs/design/op2-motion-state-audio.md` + `gen2:docs/reports/2026-07-25-op2-audio-cue-deployment.md` | 음성 큐. **설계=Darwin, 보고=gen2, 에셋=Darwin/tools/audio-cues — 3곳에 흩어져 있다** |
| 4 | `gen2:docs/handoff/2026-06-14-darwinforge-full-handoff.md` | 콜드스타트 인계. 구조 파악용이며 **현재 상태는 1·3번이 우선** |
| 5 | `gen2:docs/ssh-parity-contract.md` §G.1a + `docs/protocols/walklab-onboard-brokering.md` | BINDING 계약. uplink 는 **공백 구분** `"ip port"` — 콜론이면 TEL2 UDP 무성 실패 |

## 읽지 마라 (컨텍스트 방어)

| 경로 | 이유 |
|---|---|
| `Darwin:docs/research/` (~170 파일) | GP/TinyWave 전용. OP2 데모와 무관 |
| `.claude/worktrees/` | 세션 스냅샷, 수백 커밋 뒤처짐 |
| `Darwin:firmware-patches/` | 구세대 사본 (코드·문서 모두) |
| `docs/handoff/` 대부분 | 과거 인계, 대부분 superseded |

---


## ⚠️ stale (8건)

> 사실과 달라진 내용을 담고 있다. **인용하기 전에 반드시 교차검증**하라.

| 문서 | 비고 |
|---|---|
| `Darwin:/docs/design/README.md` | 93 lines, dated '2026-06-11 기준'. Authoritative ONLY for the Bioloid GP/TinyWave P0 canonical path (§'Bioloid GP / TinyWave P0 정본 경로', 14 entries — all 14 target files VERIFIED to exist). STALE for DARwIn: its §1 table omits anbernic-gait-upgrade.md, gamepad-kick-motion.md, anbernic-control-current.m |
| `Darwin:/docs/design/handheld-direct-pilot-upgrade.md` | 273 lines. VERIFIED MISSING the 폐기 banner that the gen2 copy carries at lines 13-22. Reading this copy, an agent will believe EVIOCGKEY-poll = pad liveness, LB=deadman, RB=turbo, cockpit 1:1 — all four disproven on hardware. Use the gen2 copy (290 lines) or anbernic-control-current.md instead. |
| `Darwin:/docs/design/implementation-prompts.md` | 689 lines. Adds a 2026-07-03 GP/TinyWave warning header and two GP-specific prompt blocks that the gen2 copy lacks — but it is VERIFIED MISSING the '⚠️ 폐기 (2026-06-14)' note that sits at gen2 line 217 retiring the P7 gamepad mapping. So it is newer for GP and older for DARwIn simultaneously. Uncommi |
| `Darwin:/docs/deploy/APP_STORE_CONNECT_GUIDE.md` | Only difference from the gen2 copy is the bundle ID: Darwin says com.robotis.darwinforge (2 places), gen2 says com.yuseokkim.darwinforge. The gen2 value matches the recorded App Store review state (scenario B). Darwin's copy is wrong. |
| `Darwin:/docs/guides/REAL_ROBOT_E2E_GUIDE.md` | 255 lines, dated 2026-05-19 'v1.11.14.7 기준', and its setup step still says 'PR #37 머지 후 swift build → swift run DarwinForgeApp'. That contradicts the current build reality (make run / scripts/run-app.sh, and mic/TCC features REQUIRE the .app bundle). Companion docs HARDWARE_VERIFICATION.md and walk- |
| `Darwin:/docs/DESIGN_CONVERSATIONAL_UX.md` | 981 lines — the single largest file at docs root. Dated 2026-05-10, status literally '사용자 승인 대기 → 구현 진입 예정'. Two and a half months later the app shipped a cockpit/teleop UX instead, and voice features were hidden for App Store review. Do not use as a spec for current UI. |
| `Darwin:/docs/walk-lab` | 7 files / 3,303 lines, identical in both repos. V1_DESIGN.md plus smoke/pilot user guides from the v1.11.x Mac-drives-the-gait era. The architecture they document was replaced by onboard walklab brokering; PILOT_PRODUCTION_ENTITLEMENTS.md is also entangled with the App Store entitlement rejection th |
| `Darwin:/firmware-patches/walklab-brokerage` | NOT a docs file, but the single most dangerous path in the repo and the reason the doc split matters. VERIFIED by line count: GamepadPilot.cpp 596 vs gen2's 957; WalkLabBrokerage.cpp 1550 vs 2147; and Darwin is MISSING AudioCue.cpp/.h, BrokerageActions.h, ModeButton.h entirely. Only the gen2 copy ma |


## 🔁 대체됨 (7건)

> 더 최신 문서가 대체했다. 역사적 맥락이 필요할 때만 읽어라.

| 문서 | 비고 |
|---|---|
| `gen2:/docs/design/handheld-direct-pilot-upgrade.md` | 290 lines. Superseded by anbernic-control-current.md + gamepad-kick-motion.md + the 2026-06-14 hardening docs, but it says so itself: a 폐기 banner at lines 13-22 lists the four dead assumptions and points at the current source. Safe to read as design history; do not lift mappings from the body. |
| `Darwin:/docs/design/cockpit-latency-hardening.md` | Identical in both repos, dated 2026-06-11, 35 confirmed issues. Superseded in part by docs/reports/2026-06-13-latency-network-investigation.md (gen2-only), which re-verified all 35 against current code and classifies most P0/P1 as already shipped. Read the investigation first; use this doc only for  |
| `Darwin:/docs/design/ax12-controller-teleop-deploy.md` | 455 lines. Self-labelled 'P0 정본 아님' in three places (its own line 55 'Superseded claim quick map', line 94 GPT-research section, and the Darwin design index row). Direct-bus streaming is NOT the canonical path; GP uses Virtual RC-100 / RoboPlus assisted deploy, TinyWave uses Motion Creator assisted  |
| `Darwin:/docs/reports/2026-06-29-robotis-multirobot-open-source-followup.md` | 312 lines. Carries an explicit 2026-07-02 supersession note at the top: historical/reference only; OP3, TurtleBot3, OpenManipulator, AI Worker, Protocol 2.0, ROS 2 follow-ups are NOT current scope. Active P0 is GP + TinyWave only. Untracked. |
| `Darwin:/docs/reports/2026-06-14-rog-ally-fpv-failure-theory-report.md` | 614 lines with a proper top-of-file '⚠️ SUPERSEDED (2026-06-17 해소됨)' banner. Its central verdict ('there is no real app on the Ally side') was invalidated by W1/W2 and by the 2026-06-17 on-hardware success. Kept as historical record only. This is one of only TWO files in the whole Darwin corpus with |
| `Darwin:/docs/diagnosis` | 18 files / 5,996 lines, all dated 2026-05-19..2026-05-23, identical in both repos. Gyro-balance / walk-pipeline / teach-mode audits from the v1.11.x era. Only one carries an explicit deprecation pointer (PHASE_3_MOTION_CATALOG_BLENDING_PLAN_v2 marks the v1 as deprecated). Superseded in substance by  |
| `Darwin:/docs/prd` | 14 files / 7,335 lines, identical in both repos. README lists only two 'active' PRDs (motion-synthesis-v1 Draft, Ally 01_PRD Draft). The teleop-v1 family (teleop-v1.md, -audit, -reality-check, -v1.0/-v1.1 impl prompts) is v1-era and superseded by the design/ wave documents and by anbernic-control-cu |


## 🚫 함정 (5건)

| 문서 | 비고 |
|---|---|
| `Darwin:/docs` | 445 .md files, 109,759 lines (+~30 .json/.toml). Reading it whole is impossible within any context budget. Verified by find/wc. 37% of it (docs/research, 142 files / 40,498 lines) is about a DIFFERENT robot family (Bioloid GP / TinyWave), not DARwIn-OP2. Never glob this directory. |
| `Darwin:/docs/research` | 142 .md + ~30 .json = 40,498 lines, 37% of the Darwin doc corpus, all dated 2026-06-29..2026-07-03, ALL UNTRACKED in git. Concerns Bioloid GP and TinyWave — a different robot family with no onboard PC. Zero relevance to a DARwIn-OP2 demo. Filenames are near-identical ('...-residual-sweep.md' ×20+),  |
| `Darwin:/docs/handoff` | 42 files / 11,047 lines in Darwin (44 / 11,562 in gen2). All but three are dated 2026-05-12..2026-06-08 — session-handoff prompts written for specific past sessions, referencing branches and HEADs that no longer exist. Very few carry supersession banners. Grepping here returns confident, obsolete in |
| `Darwin:/docs/inspiration` | 90 files / 13,099 lines across 17 topic folders (simulation, ROBOTIS tools, humanoid platforms, motion-authoring UIs, LLM robotics, mocap, protocols...). Reference/market-survey material about OTHER systems, not about this codebase. Nothing here constrains implementation. Large enough to blow a cont |
| `gen2:` | The newest and most authoritative material is NOT in git. git status shows the two 2026-07-25 reports untracked, AudioCue.cpp/.h + ModeButton.h + test_audio_mode.cpp untracked, and GamepadPilot/WalkLabBrokerage/BrokerageActions modified. Also a staged deletion of the tracked Mach-O test binary tests |


## ✅ 정본 (37건)

| 문서 | 비고 |
|---|---|
| `gen2:/docs` | 316 .md / 70,434 lines. VERIFIED: 298 of the 316 files are byte-identical to the Darwin copies; only 6 shared files differ, and gen2 wins on 5 of those 6. For DARwIn-OP2 / onboard / teleop work this tree is the newer mirror. It lacks docs/research entirely (that is Darwin-only). |
| `Darwin:/docs` | VERIFIED by per-file diff: the ONLY shared docs that differ between the two repos are design/README.md, design/handheld-direct-pilot-upgrade.md, design/implementation-prompts.md, protocols/mobile-relay-v1.md, ssh-parity-contract.md, deploy/APP_STORE_CONNECT_GUIDE.md. Everything else is identical — s |
| `gen2:/docs/design/README.md` | 62 lines. Newer on the DARwIn track: §4 carries a '2026-06-14 갱신' banner and the §1 table adds anbernic-gait-upgrade.md and gamepad-kick-motion.md rows plus updated Ally W1 status. GAP: the table still does NOT list anbernic-control-current.md or anbernic-dongle-direct-control-hardening.md even thou |
| `gen2:/docs/design/anbernic-control-current.md` | 182 lines, 2026-06-14. Header: '이 문서가 현행 조종계의 단일 출처'. Explicitly deprecates handheld-direct-pilot-upgrade.md H0/P7. PARTIALLY STALE in §0 only: it says 'HEAD = 8cdc282 · 로봇 OFF · D-패드 미배포' — contradicted by the 2026-07-25 anbernic-demo-enhancement report, which records deployment + first real-robot  |
| `gen2:/docs/reports/2026-07-25-anbernic-demo-enhancement.md` | 255 lines, 2026-07-25 — the NEWEST real-robot state. Head=50° up, 150% head speed, D-pad long-press for expression motions (M1~M4 confirmed non-transmitting), cross-axis gate, pose-sync before Action handoff. It carries the canonical-source warning verbatim: the Darwin repo's firmware-patches/walkla |
| `gen2:/docs/reports/2026-07-25-op2-audio-cue-deployment.md` | 219 lines, 2026-07-25. Build/deploy/restart/operate all verified on hardware. madplay crashes (glibc heap corruption) → replaced by aplay + WAV; 49 Korean cues, ~70ms onboard overhead, 0 zombies. Asset/tool canonical location is the OTHER repo: Darwin/tools/audio-cues/. Untracked. |
| `Darwin:/docs/design/op2-motion-state-audio.md` | 507 lines, 2026-07-25. The design behind the audio-cue deployment. Confirms on-hardware probe results: ALC662 card0/dev0 analog out works, aplay OK, madplay crashes. Its implementation report lives in the gen2 repo — cross-repo pair. NOT listed in docs/design/README.md, and UNTRACKED in git; an agen |
| `Darwin:/docs/design/darwin-cad-app-context-prompt.md` | 136 lines, paths verified 2026-07-05. A copy-paste onboarding prompt for a CAD/rigging/animation editor reusing the SceneKit viewport + 20-DOF rig + 512-byte motion page parser. Scope is authoring, not the OP2 demo. Untracked, and absent from docs/design/README.md. |
| `gen2:/docs/design/implementation-prompts.md` | 424 lines. P1~P12 copy-paste session prompts with checkbox tracking; carries the 2026-06-14 deprecation of the P7 mapping. Authoritative for DARwIn/Switch/Ally prompts; contains no GP/TinyWave material. |
| `gen2:/docs/protocols/mobile-relay-v1.md` | gen2 693 lines vs Darwin 661 — gen2 adds §6.7.1 (walk conflation: 10Hz latest-wins throttle, STOP never throttled, two-lane SAFETY/MOVING slots, supersede-ACK rule, and an honest note that real coalescing ≈ never happens) and §12.1 (latency JSON sink). The Darwin copy silently lacks both. |
| `gen2:/docs/ssh-parity-contract.md` | 648 lines, marked BINDING for W1–W6. gen2 adds §G.1a that the Darwin copy (637 lines) lacks: /tmp/df-walklab-uplink body is SPACE-separated 'ip port', NOT 'ip:port' — a colon silently kills TEL2 UDP push (masked by the 5Hz file fallback), and df_udp.py::uplink_value emits the colon form as a latent  |
| `Darwin:/docs/protocols/walklab-onboard-brokering.md` | 101 lines, marked '상태: 활성 — 단일 source-of-truth' for Mac ↔ patched demo-pilot. Identical in both repos. Short and high-value: best small doc for understanding the Mac→robot command path. |
| `gen2:/docs/design/gamepad-kick-motion.md` | 327 lines. LB=left kick page 13, RB=right kick page 12, onboard C++ only (getup state-machine clone). Turbo RB×1.3 removed by user decision. Kick page numbers cross-verified 4 ways. gen2-only file — does not exist in the Darwin repo. |
| `gen2:/docs/design/anbernic-dongle-direct-control-hardening.md` | 263 lines, 2026-06-14, with an explicit implementation-status box (A1/A2/B2/B3 done, host green 257+188; B1-2 eventfd deferred; C1 silence-threshold pending hardware). Its §DOC row is itself a documentation-staleness audit naming handheld-direct-pilot-upgrade.md and P7-H1 as stale. gen2-only; absent |
| `gen2:/docs/design/anbernic-gait-upgrade.md` | 97 lines. Explicitly certified 'not outdated — in sync with code' by the hardening doc's DOC audit row. Contains measured engine facts worth trusting: MX28_1024 commented out so the *4 gyro branch compiles; Y/A amplitudes halved per foot; DEFAULT_Y_SWAP constant raise is INEFFECTIVE (overwritten at  |
| `Darwin:/docs/design/walklab-onboard-teleop-upgrade.md` | Identical in both repos. Robot-side algorithm + command/telemetry contract (O0/O1/O2/O4 code done, O3 not started). Notes bgain/blevel are dead letters (WalkLabBrokerage.cpp:612-613 '현재 미적용') so Mac UI balance sliders do nothing — a live gotcha, not a superseded claim. |
| `gen2:/docs/reports/2026-06-13-latency-network-investigation.md` | 86 lines — dense and current. Names the four real remaining bottlenecks: per-command new ssh process + 1.5s grep ACK poll (4-8Hz), the O1 UDP command/E-STOP stack being 100% unwired dead code because the Mac never handshakes, no wired re-probe during a session (wired measured 166x faster), and zero  |
| `Darwin:/docs/design/bus-direct-teleop-upgrade.md` | Identical in both repos. D0/D1/D2 done with commit hashes, D3 pending hardware. Relevant only if the demo uses the USB/bus path rather than onboard walklab. |
| `Darwin:/docs/design/controller-mapping-uiux.md` | Identical in both repos, marked complete (P1~P3 + driver consumption shipped). Source of mapping semantics. Note the recorded caveat that the legacy watcher path still hardcodes mappings. |
| `Darwin:/docs/design/3d-viewport-enhancement.md` | Identical in both repos, all waves W0–W5 complete. Only relevant to demo work if the demo shows the 3D cockpit. Contract to preserve: 30fps, isFullyIdle, 0-alloc pools, wantsHDR=false, headless snapshot regression. |
| `Darwin:/docs/research/2026-07-01-bioloid-gp-tinywave-master-research-index.md` | 518 lines. THE entry point if and only if the task is GP/TinyWave. Its own usage note says read 'Current decision stack' first, then 'Requirement source-of-truth index'. All 14 files in the Darwin design index's canonical path were verified present on disk. |
| `Darwin:/docs/research/2026-07-02-gp-tinywave-p0-implementation-backlog-and-acceptance-plan.md` | 576 lines. Named by both the design index and the recorded project memory as the implementation ticket baseline for GP/TinyWave P0. Only relevant off the DARwIn track. |
| `Darwin:/docs/research/2026-07-02-gp-tinywave-contradiction-sweep-and-supersession-map.md` | 217 lines. The corpus's own contradiction register — classifies which old phrasings must be fixed vs. which may stay as historical/test context. If an agent must touch the GP/TinyWave corpus, this plus the reference-integrity audit are the cheapest way to avoid citing a retracted claim. |
| `Darwin:/docs/reports/2026-06-17-ally-fpv-wireless-control-success.md` | 105 lines. Supersedes the failure-theory report. On-hardware verified: walk + head over UDP ~12ms, branch claude/ally-w1-core. Darwin-only file (does not exist in gen2). |
| `Darwin:/docs/reports/2026-06-13-rgg01-bringup.md` | 163 lines, user-witnessed. Records the P1-severity defect found and fixed (E-STOP recovery did not restore joint enable — 'ACK ≠ servo written') and the F10b mapping redesign. Present in both repos, identical. High signal-per-line for anyone touching E-STOP recovery. |
| `gen2:/docs/reports/2026-06-15-anbernic-haptic-feedback.md` | 197 lines, on-hardware success. FF_RUMBLE on dongle 045e:028e; fall (2s), max-speed (450ms repeat), kick (1s). USB-local so no comms impact. gen2-only. |
| `gen2:/docs/reports/2026-07-21-gen2-wireless-ssh-connection.md` | 128 lines, 2026-07-21. Introduces the RobotProfile abstraction (.op2 vs .gen2). Confirms the OP2 path is unchanged: 192.168.123.1 / robotis / RSA key / NOPASSWD sudo. Read this before assuming any connection code is OP2-specific. gen2-only. |
| `gen2:/docs/reports/2026-06-rollup.md` | 93 lines covering a month of work in eight arcs with commit hashes and explicit verified/unverified flags. Its statistics section is the ground truth to cite: Rust 382/382 measured; Swift counts are DECLARATION counts (~3577 UI + ~151 iOS func test*), pass counts unverified. Says older 'NN tests' fi |
| `gen2:/docs/handoff/2026-06-14-darwinforge-full-handoff.md` | 384 lines, written expressly for a cold-start agent. TL;DR covers stack, HEAD, measured test numbers, and the active frontier (gamepad direct control). Now ~6 weeks old, so its 'current HEAD 8cdc282' and deployment claims are overtaken by the two 2026-07-25 reports — read it for structure, not for c |
| `Darwin:/docs/decisions` | 15 files / 796 lines — the smallest high-value block in the corpus (~53 lines each). Identical in both repos. ADR-009..013 define the Rust/Swift boundary that CLAUDE.md points at. Note the index itself flags ADR-006/007/008 as '(Phase 3)' placeholders. Cheap enough to read whole. |
| `Darwin:/docs/firmware-reference` | 13 files / 4,545 lines, identical in both repos. Documents the 2015-03-26 ROBOTIS-OP2 factory image as ground truth (Ubuntu 12.04, kernel 3.2.66-op2, Framework SVN r90). The image itself lives under firmware-backups/ which is gitignored — so the docs may describe files an agent cannot open. 06-actio |
| `Darwin:/docs/protocols` | 6 files / ~1,069 lines. dynamixel-1.0.md is the implemented spec; the README labels dynamixel-2.0.md and cm-730-740.md as '(Phase 2)' — i.e. the README's own status markers may lag the files that now exist. walklab-onboard-brokering.md and mobile-relay-v1.md are the two operationally live ones. |
| `Darwin:/docs/motion-format` | 5 files / 597 lines, identical in both repos. page-format.md / mtn-format.md / page-catalog-motion4096.md describe the 512-byte motion page and the factory page catalog — required reading before touching Action pages (e.g. the kick pages 12/13, D-pad pages 15/16/70/71). |
| `Darwin:/docs/architecture` | 6 files / 1,351 lines, identical in both repos. joint-conventions.md and op1-vs-op2-matrix.md are the ones that prevent sign/ID mistakes; walking-algorithm-design.md and walking-engine.md predate the 'let the robot run its own Walking.cpp' decision, so treat those two as design background rather tha |
| `Darwin:/docs/01_PRD.md` | Six-file program harness (01_PRD 60L, 02_PLAN 53L, 03_ACCEPTANCE 83L, 04_CHECKLIST 47L, 05_FABLE_REVIEW_RESULT 316L, 06_SUMMARY 138L), identical in both repos. 02 states plainly that the truth source for progress is elsewhere (design/implementation-prompts.md checkboxes + design/README.md §1 table)  |
| `gen2:/docs/app-review` | 5 files / 797 lines, exists ONLY in gen2. 2026-06-13-pass-master-plan.md is the recorded plan; the 2026-06-11 rejection doc explains the 2.4.5 entitlement issue. Consistent with the gen2 copy of APP_STORE_CONNECT_GUIDE.md (bundle ID com.yuseokkim.darwinforge). Remaining work is portal-side, not code |
| `gen2:/PROGRESS.md` | gen2 versions are newer and larger (PROGRESS 23,304 B / ROADMAP 10,161 B / BLOCKERS 12,007 B, mtime 2026-07-21) vs the Darwin copies (16,332 / 6,973 / 8,961 B, mtime 2026-06-15). Use the gen2 trio. CLAUDE.md calls PROGRESS.md the living status doc but points at the Darwin copy — that pointer is stal |


## 🔧 도구 (2건)

| 문서 | 비고 |
|---|---|
| `Darwin:/docs/harness` | 10 files / 2,116 lines. Mixed: engineering-foundations.md and data-model.md are cable/BOM theory; telemetry-harness.md, real-robot-verification.md (dated 2026-05-20, harness v1.13.1) and ssh-connection-logging.md describe the logging system. The verification doc's evidence is 2+ months old — treat i |
| `Darwin:/docs/MAC_RUN_GUIDE.md` | 156 lines, identical in both repos. Build/run entry point. Cross-check against CLAUDE.md, which carries the harder constraint: swift run has no Info.plist, so mic/TCC features crash — use bash scripts/run-app.sh. |

