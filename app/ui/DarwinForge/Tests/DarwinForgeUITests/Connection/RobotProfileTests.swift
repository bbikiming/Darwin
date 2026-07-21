import XCTest
@testable import DarwinForgeUI

/// **Gen2 무선 SSH (2026-07-21)** — RobotProfile 계약 테스트.
///
/// OP2 프로파일이 종전 하드코딩 동작과 동일한지(회귀 없음), Gen2 프로파일이 실측
/// 프로파일(darwin-m2.local / yuseok / ed25519 / 비밀번호 sudo / demo 우선)을 정확히
/// 반영하는지 검증한다.
final class RobotProfileTests: XCTestCase {

    // MARK: - 프로파일 필드 (실측 값 고정)

    func testOP2ProfileMatchesLegacyHardcodedValues() {
        let p = RobotProfile.op2
        XCTAssertEqual(p.sshUser, "robotis")
        XCTAssertEqual(p.identityFileName, "id_rsa_darwin")
        XCTAssertTrue(p.legacyServerCompat)
        XCTAssertEqual(p.hostCandidates, [DFConnectionConstants.robotEthernetIP])
        XCTAssertEqual(p.demoBinaryNames, ["demo-pilot", "demo"])
        XCTAssertEqual(p.frameworkRootCandidates,
                       ["$HOME/Framework", "$HOME/darwin", "/darwin", "/robotis"])
        XCTAssertEqual(p.sudoMode, .passwordless)
        XCTAssertTrue(p.supportsLanBridge)
        XCTAssertFalse(p.bootAutostartsDemo)
    }

    func testGen2ProfileMatchesMeasuredRobotFacts() {
        let p = RobotProfile.gen2
        XCTAssertEqual(p.sshUser, "yuseok")
        XCTAssertEqual(p.identityFileName, "id_ed25519_darwinop")
        XCTAssertFalse(p.legacyServerCompat, "Ubuntu 22.04 OpenSSH — +ssh-rsa 불필요")
        // FR-1: 호스트 우선순위 — mDNS → Mac 인터넷 공유 유선 → 직결 레거시.
        XCTAssertEqual(p.hostCandidates,
                       ["darwin-m2.local", "192.168.2.2", "192.168.123.2"])
        // Gen2 바이너리명은 `demo` (demo-pilot 아님) — 우선 탐색.
        XCTAssertEqual(p.demoBinaryNames.first, "demo")
        // 프레임워크 루트: /home/yuseok/darwin 1순위, /robotis 심볼릭 링크 2순위.
        XCTAssertEqual(p.frameworkRootCandidates.first, "$HOME/darwin")
        XCTAssertEqual(p.frameworkRootCandidates[1], "/robotis")
        XCTAssertEqual(p.sudoMode, .password)
        XCTAssertEqual(p.serialDevice, "/dev/ttyUSB0")
        XCTAssertEqual(p.cameraDevice, "/dev/video99")
        XCTAssertEqual(p.expectedArchToken, "aarch64")
        // 2026-07-21 실기: 자동실행 = systemd darwin-demo.service (Restart=on-failure).
        XCTAssertEqual(p.bootAutostartUnit, "darwin-demo")
        XCTAssertTrue(p.bootAutostartsDemo)
        // 2026-07-21 실기 strings: ARM64 포트엔 OP2 주입 문장이 없다 — 클래스명+ACK 경로.
        XCTAssertEqual(p.demoPatchMarkers, ["WalkLabBrokerage", "/tmp/df-walklab-ack"])
        XCTAssertFalse(p.supportsLanBridge, "Gen2 는 SSH 온보드 전용")
    }

    func testDefaultHostAndDemoSearchDirs() {
        XCTAssertEqual(RobotProfile.gen2.defaultHost, "darwin-m2.local")
        XCTAssertEqual(RobotProfile.gen2.demoSearchDirs.first,
                       "$HOME/darwin/Linux/project/demo")
        XCTAssertEqual(RobotProfile.op2.defaultHost, DFConnectionConstants.robotEthernetIP)
    }

    // MARK: - SSH 옵션

    func testSSHOptionsUsesIdentityOnlyWhenFileExists() {
        let gen2 = RobotProfile.gen2
        let withKey = gen2.sshOptions(fileExists: { _ in true })
        XCTAssertTrue(withKey.identityFile?.hasSuffix(".ssh/id_ed25519_darwinop") == true)
        XCTAssertTrue(withKey.multiplex, "키 존재 = ~/.ssh 존재 → ControlMaster 활성")
        XCTAssertFalse(withKey.legacyServerCompat)

        let withoutKey = gen2.sshOptions(fileExists: { _ in false })
        XCTAssertNil(withoutKey.identityFile, "키 없으면 ssh 기본 키 탐색")
        XCTAssertFalse(withoutKey.multiplex)
    }

    func testOP2SSHOptionsParityWithLegacyDefaults() {
        // 종전 SSHShell.defaultOptions() 동작: id_rsa_darwin 존재 시 identity+multiplex,
        // legacy compat 항상 켬. 프로파일 버전이 동일해야 기존 로봇 회귀가 없다.
        let op2 = RobotProfile.op2.sshOptions(fileExists: { _ in true })
        XCTAssertTrue(op2.identityFile?.hasSuffix(".ssh/id_rsa_darwin") == true)
        XCTAssertTrue(op2.legacyServerCompat)
        XCTAssertTrue(op2.multiplex)
        XCTAssertTrue(op2.identitiesOnly)
    }

    // MARK: - sudo 래핑 (Gen2 비밀번호 sudo)

    func testPreparedCommandWrapsSudoWithWarmupAndStdin() {
        let gen2 = RobotProfile.gen2
        let cmd = "sudo killall demo 2>/dev/null; echo done"
        let prepared = gen2.preparedCommand(cmd, sudoPassword: "secret")
        XCTAssertTrue(prepared.command.hasPrefix(RobotProfile.sudoWarmupPrefix))
        XCTAssertTrue(prepared.command.hasSuffix(cmd))
        XCTAssertEqual(prepared.stdin, "secret\n")
        XCTAssertFalse(prepared.missingSudoPassword)
        // 비밀번호는 명령행에 절대 포함 금지 (ps/로그 노출 방지).
        XCTAssertFalse(prepared.command.contains("secret"))
    }

    func testPreparedCommandReportsMissingPassword() {
        let prepared = RobotProfile.gen2.preparedCommand("sudo true", sudoPassword: nil)
        XCTAssertTrue(prepared.missingSudoPassword)
        XCTAssertNil(prepared.stdin)
    }

    func testPreparedCommandPassthroughWithoutSudoOrOnOP2() {
        // sudo 없는 명령 — Gen2 여도 래핑 없음 (불필요한 stdin/워밍업 회피).
        let noSudo = RobotProfile.gen2.preparedCommand("cat /tmp/df-walklab-telemetry",
                                                       sudoPassword: "x")
        XCTAssertEqual(noSudo.command, "cat /tmp/df-walklab-telemetry")
        XCTAssertNil(noSudo.stdin)
        // OP2 (passwordless) — sudo 포함이어도 종전 그대로.
        let op2 = RobotProfile.op2.preparedCommand("sudo killall demo", sudoPassword: nil)
        XCTAssertEqual(op2.command, "sudo killall demo")
        XCTAssertNil(op2.stdin)
        XCTAssertFalse(op2.missingSudoPassword)
    }

    // MARK: - mDNS 매칭 (FR-2)

    func testBonjourServiceNameMatching() {
        XCTAssertEqual(RobotProfile.matching(bonjourServiceName: "darwin-m2")?.id,
                       RobotProfile.gen2.id)
        XCTAssertEqual(RobotProfile.matching(bonjourServiceName: "Darwin-M2")?.id,
                       RobotProfile.gen2.id, "대소문자 무시")
        XCTAssertNil(RobotProfile.matching(bonjourServiceName: "some-other-host"))
        XCTAssertNil(RobotProfile.matching(bonjourServiceName: ""))
    }

    // MARK: - walkLabRobotisStart 프로파일 주입 (FR-1)

    func testWalkLabStartOP2KeepsLegacyPathOrder() {
        let script = RobotSetupCommand.walkLabRobotisStart(profile: .op2)
        // 종전 하드코딩과 동일한 8개 후보 (demo-pilot 4 + demo 4).
        for dir in ["$HOME/Framework", "$HOME/darwin", "/darwin", "/robotis"] {
            XCTAssertTrue(script.contains("\"\(dir)/Linux/project/demo/demo-pilot\""))
            XCTAssertTrue(script.contains("\"\(dir)/Linux/project/demo/demo\""))
        }
        // demo-pilot 루프가 demo 루프보다 먼저 (OP2 우선순위 보존).
        let pilotIdx = script.range(of: "/Linux/project/demo/demo-pilot")!.lowerBound
        let demoLoopIdx = script.range(of: "`demo` 후보")!.lowerBound
        XCTAssertLessThan(pilotIdx, demoLoopIdx)
        // 핵심 마커/게이트 보존 — 회귀 방지.
        for marker in ["DF_READY_START=brokerage_ready", "DF_READY_START=ack_timeout",
                       "walklab-active", "camera stream pump",
                       "ROBOTIS onboard brokerage, switch fix"] {
            XCTAssertTrue(script.contains(marker), "\(marker) 누락")
        }
        // 무인자 별칭 == OP2 (기존 호출부 동작 보존).
        XCTAssertEqual(RobotSetupCommand.walkLabRobotisStart, script)
    }

    func testWalkLabStartGen2PrefersDemoAndGen2Paths() {
        let script = RobotSetupCommand.walkLabRobotisStart(profile: .gen2)
        // Gen2 1순위 후보: $HOME/darwin(=/home/yuseok/darwin) 의 `demo`.
        XCTAssertTrue(script.contains("\"$HOME/darwin/Linux/project/demo/demo\""))
        XCTAssertTrue(script.contains("\"/robotis/Linux/project/demo/demo\""),
                      "/robotis 심볼릭 링크 경유 패리티 경로")
        // `demo` 루프가 `demo-pilot` 루프보다 먼저.
        let demoIdx = script.range(of: "`demo` 후보")!.lowerBound
        let pilotIdx = script.range(of: "`demo-pilot` 후보")!.lowerBound
        XCTAssertLessThan(demoIdx, pilotIdx)
        // 부팅 root 잔존 파일 선제 정리 (sticky /tmp write 거부 방지).
        XCTAssertTrue(script.contains("sudo -n rm -f /tmp/df-pilot-mode /tmp/df-walklab-cmd"))
        // Gen2 마커: 실기 바이너리의 정본 문자열 (OP2 주입 문장 아님 — 2026-07-21 확인).
        XCTAssertTrue(script.contains("grep -qa \"WalkLabBrokerage\""))
        XCTAssertTrue(script.contains("grep -qa \"/tmp/df-walklab-ack\""))
        XCTAssertFalse(script.contains("ROBOTIS onboard brokerage, switch fix"),
                       "Gen2 게이트에 OP2 마커가 남으면 실기 기동이 거부된다")
        // systemd 자동실행 정지 — killall 재스폰(Restart=on-failure) 방지.
        XCTAssertTrue(script.contains("sudo -n systemctl stop darwin-demo"))
        // 데몬 기동 = systemd restart (User=root — nohup 백그라운드 sudo 티켓 문제 회피).
        XCTAssertTrue(script.contains("sudo -n systemctl restart darwin-demo"))
        XCTAssertTrue(script.contains("DF_READY_START=unit_restart_failed"))
        XCTAssertFalse(script.contains("nohup sudo -n \"$BIN\""),
                       "Gen2 는 nohup 백그라운드 sudo 를 쓰지 않는다(티켓 미상속)")
        // OP2 스크립트: systemctl 미포함, nohup 경로 유지 (회귀 방지).
        let op2 = RobotSetupCommand.walkLabRobotisStart(profile: .op2)
        XCTAssertFalse(op2.contains("systemctl"))
        XCTAssertTrue(op2.contains("nohup sudo -n \"$BIN\""))
    }

    // MARK: - 자동실행 demo 원상 복구 (FR-4)

    func testDemoAutostartRestoreContract() {
        let script = RobotSetupCommand.demoAutostartRestore(profile: .gen2)
        XCTAssertTrue(script.contains("sudo killall demo demo-pilot"))
        // walklab 모드 파일 제거 — 자동실행(READY) 상태로 복귀.
        XCTAssertTrue(script.contains("rm -f /tmp/df-pilot-mode"))
        // 원상 복구 = systemd 유닛 재기동 (수동 nohup 아님 — 실기 darwin-demo.service).
        XCTAssertTrue(script.contains("systemctl start darwin-demo"))
        XCTAssertTrue(script.contains("systemctl is-active"))
        for marker in ["DF_RESTORE=ok", "DF_RESTORE=unit_start_failed",
                       "DF_RESTORE=start_failed"] {
            XCTAssertTrue(script.contains(marker))
        }
    }

    // MARK: - SSH 키 셋업 명령 (프로파일 인식)

    func testKeyAuthSetupCommandGen2UsesEd25519WithoutLegacyCompat() {
        let cmd = SSHShell.keyAuthSetupCommand(profile: .gen2, host: "darwin-m2.local")
        XCTAssertTrue(cmd.contains("ssh-keygen -t ed25519"))
        XCTAssertTrue(cmd.contains("~/.ssh/id_ed25519_darwinop"))
        XCTAssertTrue(cmd.contains("yuseok@darwin-m2.local"))
        XCTAssertFalse(cmd.contains("+ssh-rsa"), "최신 서버 — 구형 호환 옵션 불필요")
    }

    // MARK: - FR-5: Gen2 SSH 인자 (명령 왕복 경로 패리티)

    func testSSHArgumentsForGen2TargetAndOptions() {
        let options = RobotProfile.gen2.sshOptions(fileExists: { _ in true })
        let args = SSHShell.sshArguments(
            host: "darwin-m2.local", user: RobotProfile.gen2.sshUser,
            command: RobotSetupCommand.walkLabRobotisEstop,
            connectTimeoutSeconds: 5, options: options)
        // 마지막 2개 요소 = target, command (순서 보장 계약).
        XCTAssertEqual(args[args.count - 2], "yuseok@darwin-m2.local")
        XCTAssertEqual(args.last, RobotSetupCommand.walkLabRobotisEstop)
        XCTAssertTrue(args.contains("-i"))
        XCTAssertTrue(args.joined(separator: " ").contains("id_ed25519_darwinop"))
        XCTAssertFalse(args.contains("PubkeyAcceptedAlgorithms=+ssh-rsa"))
    }

    /// E-STOP 은 프로토콜 동일(파일 flag + SIGTERM) — Gen2 sudo 래핑 후에도 flag touch
    /// (sudo 불요 경로)가 앞서므로 비밀번호 실패 시에도 fail-safe 로 정지 신호가 남는다.
    func testEstopCommandKeepsSudoFreeFlagPathFirst() {
        let estop = RobotSetupCommand.walkLabRobotisEstop
        let touchIdx = estop.range(of: "touch /tmp/df-walklab-estop")!.lowerBound
        let sudoIdx = estop.range(of: "sudo killall")!.lowerBound
        XCTAssertLessThan(touchIdx, sudoIdx)
        // Gen2 래핑: 워밍업 prefix + stdin 비번, 원문 보존.
        let prepared = RobotProfile.gen2.preparedCommand(estop, sudoPassword: "pw")
        XCTAssertTrue(prepared.command.hasSuffix(estop))
        XCTAssertEqual(prepared.stdin, "pw\n")
    }

    // MARK: - 진행 단계 파서 (FR-4)

    func testOnboardStageLabelParsing() {
        XCTAssertEqual(
            ConnectionStore.onboardStageLabel(fromProgressOutput: "DF_STAGE=walklab-init"),
            "① 초기화 (walklab-init)")
        // CRLF: 로봇 stdout 이 \r\n 이어도 파싱 (Swift CRLF 단일 grapheme 함정 회귀 방지).
        XCTAssertEqual(
            ConnectionStore.onboardStageLabel(fromProgressOutput: "DF_STAGE=walk-ready\r\n--- exit 0 ---"),
            "② 보행 준비 자세 (walk-ready)")
        XCTAssertEqual(
            ConnectionStore.onboardStageLabel(fromProgressOutput: "DF_STAGE=gyro-calibration"),
            "③ 자이로 캘리브레이션")
        XCTAssertNil(ConnectionStore.onboardStageLabel(fromProgressOutput: "DF_STAGE=none"))
        XCTAssertNil(ConnectionStore.onboardStageLabel(fromProgressOutput: ""))
    }

    // MARK: - 생성 스크립트 셸 문법 검증

    /// 프로파일 주입으로 *생성*되는 스크립트는 문자열 조립 실수(따옴표/루프 짝)가 곧
    /// 로봇 위 침묵 실패다 — `bash -n` 으로 두 프로파일 전부 문법 검증한다.
    func testGeneratedScriptsPassShellSyntaxCheck() throws {
        var scripts: [(String, String)] = []
        for profile in RobotProfile.all {
            scripts.append(("start-\(profile.id)",
                            RobotSetupCommand.walkLabRobotisStart(profile: profile)))
        }
        scripts.append(("restore-gen2", RobotSetupCommand.demoAutostartRestore(profile: .gen2)))
        for (name, script) in scripts {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("df-syntax-\(name)-\(UUID().uuidString).sh")
            try script.write(to: tmp, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-n", tmp.path]
            let err = Pipe()
            p.standardError = err
            try p.run()
            p.waitUntilExit()
            let errText = String(
                data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(p.terminationStatus, 0, "\(name) 스크립트 문법 오류: \(errText)")
        }
    }

    // MARK: - HostResolver

    func testHostResolverIPv4Detection() {
        XCTAssertTrue(HostResolver.isIPv4("192.168.2.2"))
        XCTAssertFalse(HostResolver.isIPv4("darwin-m2.local"))
        XCTAssertFalse(HostResolver.isIPv4("300.1.1.1"))
        XCTAssertFalse(HostResolver.isIPv4(""))
    }

    func testHostResolverPassesThroughIPv4() async {
        let resolved = await HostResolver.resolveIPv4("192.168.123.2")
        XCTAssertEqual(resolved, "192.168.123.2")
    }
}
