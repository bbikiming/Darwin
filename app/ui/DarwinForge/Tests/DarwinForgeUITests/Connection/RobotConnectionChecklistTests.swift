import XCTest
@testable import DarwinForgeUI

/// **Gen2 연결 테스트 체크리스트 (2026-07-21, FR-3)** — 명령 빌더/파서 계약 테스트.
final class RobotConnectionChecklistTests: XCTestCase {

    // MARK: - 명령 빌더

    func testSudoCommandDependsOnProfileMode() {
        let gen2 = RobotConnectionChecklist.command(for: .sudo, profile: .gen2)
        // 워밍업(-S stdin) + 티켓 재사용(-n) 둘 다 — 실제 세팅 경로와 동일 순서.
        XCTAssertTrue(gen2.contains("sudo -S -p '' -v"))
        XCTAssertTrue(gen2.contains("sudo -n true"))

        let op2 = RobotConnectionChecklist.command(for: .sudo, profile: .op2)
        XCTAssertFalse(op2.contains("-S"), "OP2 는 NOPASSWD — stdin 비번 경로 불사용")
        XCTAssertTrue(op2.contains("sudo -n true"))
    }

    func testDeviceCommandsUseProfileDevices() {
        let cm = RobotConnectionChecklist.command(for: .cm730, profile: .gen2)
        XCTAssertTrue(cm.contains("/dev/ttyUSB0"))
        let cam = RobotConnectionChecklist.command(for: .camera, profile: .gen2)
        XCTAssertTrue(cam.contains("/dev/video99"), "Gen2 카메라는 udev 별칭 /dev/video99")
        let camOP2 = RobotConnectionChecklist.command(for: .camera, profile: .op2)
        XCTAssertTrue(camOP2.contains("/dev/video0"))
    }

    func testDemoBinaryCandidateOrderFollowsProfile() {
        let paths = RobotConnectionChecklist.demoBinaryCandidatePaths(profile: .gen2)
        // Gen2: `demo` × 디렉터리 순서 먼저, 그 다음 demo-pilot.
        XCTAssertEqual(paths.first, "$HOME/darwin/Linux/project/demo/demo")
        XCTAssertTrue(paths.firstIndex(of: "/robotis/Linux/project/demo/demo")! <
                      paths.firstIndex(of: "$HOME/darwin/Linux/project/demo/demo-pilot")!)

        let op2Paths = RobotConnectionChecklist.demoBinaryCandidatePaths(profile: .op2)
        XCTAssertEqual(op2Paths.first, "$HOME/Framework/Linux/project/demo/demo-pilot")
    }

    func testDemoBinaryCommandUsesProfileMarkers() {
        let gen2 = RobotConnectionChecklist.command(for: .demoBinary, profile: .gen2)
        XCTAssertTrue(gen2.contains("WalkLabBrokerage"))
        XCTAssertTrue(gen2.contains("/tmp/df-walklab-ack"))
        XCTAssertFalse(gen2.contains("switch fix"),
                       "Gen2 실기 바이너리엔 OP2 주입 문장이 없다 (2026-07-21 확인)")
        let op2 = RobotConnectionChecklist.command(for: .demoBinary, profile: .op2)
        XCTAssertTrue(op2.contains("ROBOTIS onboard brokerage, switch fix"))
    }

    func testNeedsSudoPasswordOnlyForSudoCheckOnPasswordProfile() {
        XCTAssertTrue(RobotConnectionChecklist.needsSudoPassword(.sudo, profile: .gen2))
        XCTAssertFalse(RobotConnectionChecklist.needsSudoPassword(.sudo, profile: .op2))
        XCTAssertFalse(RobotConnectionChecklist.needsSudoPassword(.ssh, profile: .gen2))
        XCTAssertFalse(RobotConnectionChecklist.needsSudoPassword(.demoBinary, profile: .gen2))
    }

    // MARK: - 파서

    func testEvaluateSSH() {
        let ok = RobotConnectionChecklist.evaluate(.ssh, profile: .gen2,
                                                   output: "DF_SSH=ok\naarch64\n")
        XCTAssertTrue(ok.passed)
        XCTAssertTrue(ok.detail.contains("aarch64"))
        let fail = RobotConnectionChecklist.evaluate(.ssh, profile: .gen2, output: "")
        XCTAssertFalse(fail.passed)
    }

    func testEvaluateSudo() {
        XCTAssertTrue(RobotConnectionChecklist.evaluate(
            .sudo, profile: .gen2, output: "DF_SUDO=ok").passed)
        let fail = RobotConnectionChecklist.evaluate(.sudo, profile: .gen2,
                                                     output: "DF_SUDO=fail")
        XCTAssertFalse(fail.passed)
        XCTAssertTrue(fail.detail.contains("비밀번호"), "Gen2 실패 힌트는 비밀번호 재입력 안내")
    }

    func testEvaluateFramework() {
        let ok = RobotConnectionChecklist.evaluate(
            .framework, profile: .gen2, output: "DF_FRAMEWORK=$HOME/darwin")
        XCTAssertTrue(ok.passed)
        XCTAssertTrue(ok.detail.contains("darwin"))
        XCTAssertFalse(RobotConnectionChecklist.evaluate(
            .framework, profile: .gen2, output: "DF_FRAMEWORK=missing").passed)
    }

    func testEvaluateDemoBinaryRequiresAarch64OnGen2() {
        let ok = RobotConnectionChecklist.evaluate(
            .demoBinary, profile: .gen2,
            output: """
            DF_DEMO=/home/yuseok/darwin/Linux/project/demo/demo
            DF_DEMO_FILE=ELF 64-bit LSB executable, ARM aarch64, version 1 (SYSV)
            DF_DEMO_PATCH=ok
            """)
        XCTAssertTrue(ok.passed)
        XCTAssertFalse(ok.detail.contains("⚠"), "패치 마커 있으면 경고 없음")

        // x86 바이너리(예: 잘못 복사된 OP2용) → 실패해야 한다.
        let wrongArch = RobotConnectionChecklist.evaluate(
            .demoBinary, profile: .gen2,
            output: """
            DF_DEMO=/robotis/Linux/project/demo/demo
            DF_DEMO_FILE=ELF 32-bit LSB executable, Intel 80386
            DF_DEMO_PATCH=ok
            """)
        XCTAssertFalse(wrongArch.passed)
        XCTAssertTrue(wrongArch.detail.contains("aarch64"))

        // 존재하지만 패치 마커 없음 → 통과 + 경고 (조종 불가 가능성 정직 표기).
        let noPatch = RobotConnectionChecklist.evaluate(
            .demoBinary, profile: .gen2,
            output: """
            DF_DEMO=/home/yuseok/darwin/Linux/project/demo/demo
            DF_DEMO_FILE=ELF 64-bit LSB pie executable, ARM aarch64
            DF_DEMO_PATCH=missing
            """)
        XCTAssertTrue(noPatch.passed)
        XCTAssertTrue(noPatch.detail.contains("⚠"))

        XCTAssertFalse(RobotConnectionChecklist.evaluate(
            .demoBinary, profile: .gen2, output: "DF_DEMO=missing").passed)
    }

    func testEvaluateDemoBinaryOP2SkipsArchGate() {
        // OP2 는 expectedArchToken == nil — 존재만으로 통과 (기존 로봇 회귀 방지).
        let ok = RobotConnectionChecklist.evaluate(
            .demoBinary, profile: .op2,
            output: """
            DF_DEMO=/robotis/Linux/project/demo/demo-pilot
            DF_DEMO_FILE=ELF 32-bit LSB executable, Intel 80386
            DF_DEMO_PATCH=ok
            """)
        XCTAssertTrue(ok.passed)
    }

    func testEvaluateDevicesAndTmp() {
        XCTAssertTrue(RobotConnectionChecklist.evaluate(
            .cm730, profile: .gen2, output: "DF_TTY=ok").passed)
        XCTAssertFalse(RobotConnectionChecklist.evaluate(
            .cm730, profile: .gen2, output: "DF_TTY=missing").passed)
        XCTAssertTrue(RobotConnectionChecklist.evaluate(
            .camera, profile: .gen2, output: "DF_CAM=ok").passed)
        XCTAssertTrue(RobotConnectionChecklist.evaluate(
            .tmpWrite, profile: .gen2, output: "DF_TMP=ok").passed)
        // root 잔존 mode 파일 감지 — 명확한 사유 노출.
        let locked = RobotConnectionChecklist.evaluate(
            .tmpWrite, profile: .gen2, output: "DF_TMP=mode_file_locked")
        XCTAssertFalse(locked.passed)
        XCTAssertTrue(locked.detail.contains("df-pilot-mode"))
    }

    func testMarkerMapIsRobustToStderrAndCRLF() {
        let map = RobotConnectionChecklist.markerMap(
            "warning: something\r\nDF_SSH=ok\r\nDF_TTY=missing\n--- exit 0 ---")
        XCTAssertEqual(map["DF_SSH"], "ok")
        XCTAssertEqual(map["DF_TTY"], "missing")
        XCTAssertNil(map["exit"])
    }
}
