import XCTest
@testable import ForgeCore

/// **서보 goal position 을 쓰는 코드 경로의 허용 목록** (roadmap A02).
///
/// 이 테스트는 `Sources/` 전체를 훑어 위치 쓰기 버스 API 를 부르는 파일을 찾고,
/// 아래 "검토된 목록" 과 다르면 실패한다. 목적은 하나다:
///
/// > 검토되지 않은 채 서보 목표 위치를 쓰는 경로가 생기지 않게 한다.
///
/// 새 호출을 추가했다면 (또는 기존 파일에 호출을 하나 더 넣었다면) 이 테스트가
/// 깨진다. 그때 할 일:
/// 1. 그 호출이 **어떤 보호** 를 거치는지 실제로 확인한다.
/// 2. 아래 목록의 해당 항목을 고친다 (횟수, 보호, 근거).
/// 3. 보호가 없다면 `.unprotected` 로 적고 TODO 를 남긴다 — 없는 보호를 지어내지 않는다.
///
/// 목록의 각 보호 분류는 2026-12 에 해당 파일의 호출부를 읽고 적은 것이다.
///
/// **E-STOP 래치** (2026-12 통합 리뷰 수정): IntentDispatcher · JointControlView · StudioView ·
/// TeachCapture · PilotHeadTracker · WalkDiagnosticsView 와 래퍼 `applyPoseSmoothly` ·
/// `writeHeadPose` 가 쓰기 직전에 `emergencyStopActive` 를 확인한다 — goal position 쓰기는
/// 서보 토크를 다시 켜기 때문이다. `EStopLatchWriterGuardTests` 가 고정한다.
/// `writeJointPosition` 은 래치를 직접 보지 않는다 (보행 스트리밍이 쓰며 그쪽이 isHardStopped
/// 로 확인한다). 복구는 `applyPoseSlowlyForRecovery` 로 래치 중에 쓴다 — 의도된 예외.
///
/// 모든 호출자는 공통으로 Rust `JointController` 의 **관절 한계 clamp** 를 거친다
/// (`fc_joint_set_position` / `fc_joint_set_positions_many`). clamp 는 한계 밖 값을
/// 한계로 당길 뿐, 점프·속도·자기충돌을 막지 않는다 — 그래서 clamp 만 있는 호출자는
/// `.unprotected` 다.
final class BusPositionWriteAllowListTests: XCTestCase {

    // MARK: - 위치 쓰기 API (Bus.swift / BusProtocol.swift 에서 열거)

    /// `BusInterface` 의 모든 메서드와 "goal position 을 쓰는가".
    ///
    /// 프로토콜에 메서드가 추가되면 `testEveryBusInterfaceMethodIsClassified` 가 깨진다 —
    /// 새 메서드가 위치를 쓰는지 여기서 분류해야 스캔 대상에 들어간다.
    private static let busInterfaceMethods: [String: Bool] = [
        "ping": false, "scan": false, "boardSnapshot": false, "readImu": false,
        "readFsrLeft": false, "readFsrRight": false,
        "setDxlPower": false, "setTorque": false, "emergencyStop": false,
        "requestEstopPreempt": false, "clearEstopPreempt": false, "setIoTimeout": false,
        "setPosition": true,        // 한 관절 goal position (status 응답 있음)
        "setPositions": true,       // 여러 관절 SYNC_WRITE 1패킷
        "setMovingSpeed": false, "setMovingSpeeds": false, "setPGain": false,
        "readState": false,
        "motionPlaySlot": true,     // bin 페이지를 Rust MotionPlayer 로 재생 (SYNC_WRITE 연속)
        "motionPlayCancel": false,
    ]

    private static var positionWritingAPIs: [String] {
        busInterfaceMethods.filter(\.value).map(\.key).sorted()
    }

    // MARK: - 보호 분류

    enum Protection: String {
        /// `MotionExecutor` — Rust 송신 게이트(관절 한계·속도·자기충돌·0 ms·진입 전이·
        /// HighRisk 확인) + 관절 마스크.
        case sendGate
        /// `SafeMotion.verify`(전압·한계·부하·60° 분할) + moving speed + 부하 watchdog.
        case safeMotion
        /// 보행 스트리밍 — preflight, 보행 파라미터 clamp, E-STOP 재확인.
        case walkStreaming
        /// 한 관절만, 사용자가 직접 조작 (슬라이더 commit) — Rust clamp 로 한계 안.
        case singleJointJog
        /// 머리 2관절만 — 스텝 크기·범위 clamp.
        case headOnlyBounded
        /// moving speed 를 먼저 낮춘 뒤 목표를 쓴다 (서보 자체 보간). 점프 검사는 없다.
        case movingSpeedLimited
        /// Rust `precheck_motion`(HighRisk 확인·자기충돌) + 호출부의 슬롯 제한.
        case rustPrecheckSlotAllowList
        /// LLM 인텐트 — 사람 승인(HITL) 뒤에만 호출, 한 관절, `SafetyLimits` clip.
        case hitlApprovedSingleJoint
        /// 이 계층은 전달만 한다 (보호는 호출자 몫).
        case passThroughWrapper
        /// Rust clamp 외에 아무 보호도 없다.
        case unprotected
    }

    struct Caller {
        let file: String                 // Sources/ 기준 상대 경로
        let calls: [String: Int]         // API 이름 → 호출 횟수
        let protection: Protection
        let basis: String                // 근거 (읽고 확인한 것)
        var todo: String? = nil          // .unprotected 면 필수
    }

    /// **검토된 목록.** 2026-12 기준.
    private static let reviewed: [Caller] = [
        Caller(file: "DarwinForgeUI/Motion/MotionExecutor.swift",
               calls: ["setPositions": 2],
               protection: .sendGate,
               basis: "run()·applyPose() 모두 evaluate() 가 .proceed 를 낸 뒤에만 쓴다. MotionExecutorTests 가 거부 시 쓰기 0회를 고정."),
        Caller(file: "DarwinForgeUI/ConnectionStore.swift",
               calls: ["setPosition": 3, "setPositions": 1],
               protection: .safeMotion,
               basis: """
               4곳. (1) apsWriteStep — applyPoseSmoothly 경로, apsBuildContext 의 SafeMotion.verify + 분할 + \
               moving speed + 부하 watchdog. (2) writeJointPosition — dxlPower 게이트만 (점프 검사 없음). \
               (3) writeHeadPose — 머리 2관절, dxlPower 게이트. (4) applyPoseSlowlyForRecovery — moving \
               speed 80 으로 낮춘 뒤 한 번에 쓴다. 가장 강한 보호(1)로 분류했지만 (2)는 호출자에게 책임이 있다.
               """),
        Caller(file: "DarwinForgeUI/WalkLab/WalkLabSession+WalkCycleEngine.swift",
               calls: ["setPositions": 4],
               protection: .walkStreaming,
               basis: "보행 step 스트리밍 — 변경된 관절만, E-STOP(isHardStopped) 재확인, preflight 통과 후 시작."),
        Caller(file: "DarwinForgeUI/WalkLab/WalkLabSession+MobileFreeform.swift",
               calls: ["setPositions": 1],
               protection: .walkStreaming,
               basis: "모바일 자유 보행 스트리밍 — mobileFreeformClamp 로 보폭·회전 clamp, isHardStopped 재확인."),
        Caller(file: "DarwinForgeUI/WalkLab/WalkLabSession+AutoRecovery.swift",
               calls: ["motionPlaySlot": 1],
               protection: .rustPrecheckSlotAllowList,
               basis: """
               낙상 자동 기립 — 호출 직전에 page 가 10/11 인지 확인, E-STOP·취소 재확인, confirmRisk=true 로 \
               Rust precheck_motion 통과. 주의: 페이지 10/11 은 송신 게이트의 관절 한계를 통과하지 못하며 \
               (hip pitch ±90° 초과) Rust clamp 로 잘려 나간다 — forge-core tests/gate_official_pages.rs 참조.
               """),
        Caller(file: "DarwinForgeUI/JointControlView.swift",
               calls: ["setPosition": 1],
               protection: .singleJointJog,
               basis: "전문가 관절 패널의 슬라이더 commit — 한 관절, 사용자 직접 조작. 점프 크기 제한은 없다."),
        Caller(file: "DarwinForgeUI/Pilot/PilotHeadTracker.swift",
               calls: ["setPosition": 2],
               protection: .headOnlyBounded,
               basis: "공 추적 — headPan/headTilt 만, PD 스텝을 maxStepDeg 로, 결과를 pan/tiltRangeDeg 로 clamp."),
        Caller(file: "DarwinForgeUI/Studio/StudioView.swift",
               calls: ["setPosition": 1],
               protection: .movingSpeedLimited,
               basis: "Studio applyToHardware (IK 핸들 드래그 포함) — 변경된 관절에 moving speed(프로파일)를 먼저 쓰고 목표를 쓴다. SafeMotion.verify·진입 검사는 없다."),
        Caller(file: "DarwinForgeUI/Claude/IntentDispatcher.swift",
               calls: ["setPosition": 1],
               protection: .hitlApprovedSingleJoint,
               basis: "runJointSetPosition — isValidJointId + SafetyLimits.clipJointPosition, 한 관절. 사람 승인(HITL)은 이 함수가 아니라 호출 측 CommandPlan 승인 게이트가 강제한다 (CommandPlanApprovalGateTests). 점프·속도 검사는 없다."),
        Caller(file: "ForgeCore/BusActor.swift",
               calls: ["setPosition": 3, "motionPlaySlot": 1],
               protection: .passThroughWrapper,
               basis: "Bus 를 actor 로 감싼 전달 계층. 앱 소스에서 쓰기 메서드를 부르는 곳은 없다 (LiveTelemetry 는 읽기만)."),

        // ---- 보호 없음 — 지어내지 않고 그대로 적는다 ----
        Caller(file: "DarwinForgeUI/Teach/TeachCapture.swift",
               calls: ["setPosition": 1],
               protection: .unprotected,
               basis: "applySnapshot — 저장된 자세의 모든 관절에 그대로 setPosition. E-STOP 래치만 확인(2026-12 통합 리뷰 수정). moving speed 설정도, SafeMotion.verify 도, 현재 자세와의 거리 검사도 없다.",
               todo: "TODO(A02 후속): MotionExecutor.applyPose 또는 store.applyPoseSmoothly 로 옮긴다."),
        Caller(file: "DarwinForgeUI/Expert/WalkDiagnostics/WalkDiagnosticsView.swift",
               calls: ["setPosition": 1],
               protection: .unprotected,
               basis: "walkSenderTick — 진단용 보행 송신. 100 ms 마다 다리 12관절에 개별 setPosition (try? 로 실패 무시). E-STOP 래치는 매 tick 확인(2026-12 통합 리뷰 수정). preflight·진입 검사 없음.",
               todo: "TODO(A02 후속): WalkLabSession 의 보행 스트리밍 경로로 합치거나 제거한다."),
    ]

    /// API 를 정의하는 파일 — 호출자가 아니다.
    private static let apiDefinitionFiles: Set<String> = [
        "ForgeCore/Bus.swift",
        "ForgeCore/BusProtocol.swift",
    ]

    // MARK: - 2차: ConnectionStore / RobotPort 래퍼

    /// 버스 API 를 감싼 래퍼. 이 이름으로 부르는 파일도 목록에 있어야 한다 — 래퍼의
    /// 보호를 물려받지만, 누가 부르는지는 알고 있어야 한다.
    private static let wrapperAPIs: [String: String] = [
        "applyPoseSmoothly": "SafeMotion.verify + 분할 + moving speed + 부하 watchdog",
        "writeJointPosition": "dxlPower 게이트 (OFF 면 throw + E-STOP). 점프 검사 없음",
        "writeJointPositions": "RobotPort 일괄 쓰기 — 어댑터의 dxlPower 게이트",
        "writeHeadPose": "머리 2관절, dxlPower 게이트, latest-wins 코얼레싱",
    ]

    private static let reviewedWrapperCallers: [String: [String: Int]] = [
        "DarwinForgeUI/Claude/IntentDispatcher.swift": ["applyPoseSmoothly": 2],
        "DarwinForgeUI/Pilot/PilotDpad.swift": ["applyPoseSmoothly": 3],
        "DarwinForgeUI/Pilot/TeleopChannel.swift": ["applyPoseSmoothly": 3],
        "DarwinForgeUI/Pilot/Cockpit/PilotCockpitView.swift": ["writeHeadPose": 1],
        "DarwinForgeUI/WalkLab/WalkLabSession+WalkCycleEngine.swift": ["writeJointPositions": 4],
        "DarwinForgeUI/WalkLab/WalkLabSession.swift": ["applyPoseSmoothly": 2],
        "DarwinForgeUI/WalkLab/WalkLabView.swift": ["applyPoseSmoothly": 1],
    ]

    // MARK: - 스캔

    private static var sourcesRoot: URL {
        var url = URL(fileURLWithPath: #filePath)   // …/Tests/DarwinForgeUITests/X.swift
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("Sources")
    }

    /// 주석을 걷어 낸 소스. 문서 주석 속 예시 코드(`/// try? bus.setPosition(…)`)는
    /// 호출이 아니다.
    private static func codeOnly(_ source: String) -> String {
        let noBlocks = source.replacingOccurrences(
            of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        return noBlocks.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                guard let range = line.range(of: "//") else { return line }
                return line[..<range.lowerBound]
            }
            .joined(separator: "\n")
    }

    /// Sources/ 의 모든 .swift 에서 `.<api>(` 호출을 센다. 반환: 파일 → API → 횟수.
    private static func scan(apis: [String]) throws -> [String: [String: Int]] {
        let pattern = #"\.\s*("# + apis.joined(separator: "|") + #")\s*\("#
        let regex = try NSRegularExpression(pattern: pattern)
        let root = sourcesRoot
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var out: [String: [String: Int]] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let code = codeOnly(try String(contentsOf: url, encoding: .utf8))
            let ns = code as NSString
            var counts: [String: Int] = [:]
            for match in regex.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
                counts[ns.substring(with: match.range(at: 1)), default: 0] += 1
            }
            if !counts.isEmpty {
                let relative = String(url.standardizedFileURL.path
                    .dropFirst(root.standardizedFileURL.path.count + 1))
                out[relative] = counts
            }
        }
        return out
    }

    // MARK: - Tests

    /// BusInterface 에 메서드가 생기면 위치를 쓰는지 분류해야 한다.
    func testEveryBusInterfaceMethodIsClassified() throws {
        let url = Self.sourcesRoot.appendingPathComponent("ForgeCore/BusProtocol.swift")
        let code = Self.codeOnly(try String(contentsOf: url, encoding: .utf8))
        let ns = code as NSString
        let start = ns.range(of: "public protocol BusInterface")
        XCTAssertNotEqual(start.location, NSNotFound)
        // 프로토콜 본문은 첫 extension 전까지.
        let end = ns.range(of: "extension BusInterface",
                           range: NSRange(location: start.location, length: ns.length - start.location))
        XCTAssertNotEqual(end.location, NSNotFound)
        let body = ns.substring(with: NSRange(location: start.location,
                                              length: end.location - start.location))
        let regex = try NSRegularExpression(pattern: #"func\s+(\w+)\s*\("#)
        let bodyNS = body as NSString
        let declared = Set(regex.matches(in: body, range: NSRange(location: 0, length: bodyNS.length))
            .map { bodyNS.substring(with: $0.range(at: 1)) })
        XCTAssertGreaterThan(declared.count, 10, "프로토콜 본문을 제대로 읽지 못했다")

        let classified = Set(Self.busInterfaceMethods.keys)
        XCTAssertEqual(declared.subtracting(classified), [],
                       "BusInterface 에 분류되지 않은 메서드 — goal position 을 쓰는지 busInterfaceMethods 에 적으세요")
        XCTAssertEqual(classified.subtracting(declared), [],
                       "busInterfaceMethods 에 있지만 프로토콜에 없는 메서드")
        XCTAssertEqual(Self.positionWritingAPIs, ["motionPlaySlot", "setPosition", "setPositions"])
    }

    /// 핵심: 위치 쓰기 버스 API 를 부르는 파일 == 검토된 목록 (파일, API, 횟수까지).
    func testEveryPositionWriteCallerIsOnTheReviewedList() throws {
        var found = try Self.scan(apis: Self.positionWritingAPIs)
        for file in Self.apiDefinitionFiles { found.removeValue(forKey: file) }

        let reviewed = Dictionary(uniqueKeysWithValues: Self.reviewed.map { ($0.file, $0.calls) })
        XCTAssertEqual(Self.reviewed.count, reviewed.count, "목록에 같은 파일이 두 번 있다")

        let unreviewed = Set(found.keys).subtracting(reviewed.keys).sorted()
        XCTAssertEqual(unreviewed, [], """
            검토되지 않은 파일이 서보 goal position 을 씁니다. 호출부의 보호를 확인하고 \
            BusPositionWriteAllowListTests.reviewed 에 추가하세요 (보호가 없으면 .unprotected + TODO).
            """)
        let stale = Set(reviewed.keys).subtracting(found.keys).sorted()
        XCTAssertEqual(stale, [], "목록에 있지만 더는 호출하지 않는 파일 — 항목을 지우세요")

        for (file, calls) in found.sorted(by: { $0.key < $1.key }) {
            guard let expected = reviewed[file] else { continue }
            XCTAssertEqual(calls, expected, """
                \(file): 위치 쓰기 호출이 검토 때와 다릅니다. 새 호출부의 보호를 확인한 뒤 \
                목록의 횟수와 근거를 고치세요.
                """)
        }
    }

    /// 보호 없는 호출자는 숨기지 않는다 — TODO 가 있어야 하고, 집합은 고정한다.
    /// 줄이는 것은 환영 (항목을 고치면 된다). 늘리려면 이 테스트를 의식적으로 고쳐야 한다.
    func testUnprotectedCallersAreExplicitAndPinned() {
        let unprotected = Self.reviewed.filter { $0.protection == .unprotected }
        for caller in unprotected {
            XCTAssertFalse((caller.todo ?? "").isEmpty, "\(caller.file): .unprotected 는 TODO 가 필요하다")
        }
        for caller in Self.reviewed {
            XCTAssertFalse(caller.basis.isEmpty, "\(caller.file): 근거가 비어 있다")
            if caller.protection != .unprotected {
                XCTAssertNil(caller.todo, "\(caller.file): 보호가 있다면 TODO 대신 근거에 적는다")
            }
        }
        XCTAssertEqual(Set(unprotected.map(\.file)), [
            "DarwinForgeUI/Teach/TeachCapture.swift",
            "DarwinForgeUI/Expert/WalkDiagnostics/WalkDiagnosticsView.swift",
        ])
    }

    /// Motion Studio 는 실행기를 통해서만 보낸다 — view 가 버스를 직접 부르지 않는다.
    func testMotionStudioWritesOnlyThroughTheExecutor() throws {
        let found = try Self.scan(apis: Self.positionWritingAPIs)
        let motionFiles = found.keys.filter { $0.hasPrefix("DarwinForgeUI/Motion/") }.sorted()
        XCTAssertEqual(motionFiles, ["DarwinForgeUI/Motion/MotionExecutor.swift"],
                       "Motion/ 아래에서 버스에 위치를 쓰는 파일은 MotionExecutor 하나여야 한다")
        // 실행기는 SYNC_WRITE 만 쓴다 — 단일 관절 쓰기를 부르지 않는다.
        XCTAssertEqual(found["DarwinForgeUI/Motion/MotionExecutor.swift"], ["setPositions": 2])
    }

    /// 2차: 래퍼를 부르는 파일도 알고 있어야 한다.
    func testEveryWrapperCallerIsOnTheReviewedList() throws {
        var found = try Self.scan(apis: Self.wrapperAPIs.keys.sorted())
        // 래퍼를 정의·구현하는 파일은 호출자가 아니다.
        for file in ["DarwinForgeUI/ConnectionStore.swift",
                     "DarwinForgeUI/WalkLab/Ports/RobotPort.swift",
                     "DarwinForgeUI/WalkLab/Ports/MockRobotAdapter.swift"] {
            found.removeValue(forKey: file)
        }
        XCTAssertEqual(found, Self.reviewedWrapperCallers, """
            위치 쓰기 래퍼(applyPoseSmoothly / writeJointPosition(s) / writeHeadPose) 호출이 \
            검토 때와 다릅니다. reviewedWrapperCallers 를 고치세요.
            """)
    }

    /// 스캐너 자체가 동작하는지 — 주석 속 호출은 세지 않고 실제 호출은 센다.
    func testScannerIgnoresCommentsAndCountsRealCalls() throws {
        let sample = """
            /// 예시: try? bus.setPosition(j, raw: 1)
            // bus.setPositions(x)
            /* bus.motionPlaySlot(slot: 1) */
            func f() { _ = try? bus.setPosition(j, raw: 2) } // trailing bus.setPosition(k, raw: 3)
            func setPosition(_ j: JointID) {}
            let y = store.bus?.setPositions ( targets )
            """
        let code = Self.codeOnly(sample)
        let regex = try NSRegularExpression(
            pattern: #"\.\s*("# + Self.positionWritingAPIs.joined(separator: "|") + #")\s*\("#)
        let ns = code as NSString
        let hits = regex.matches(in: code, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)) }
        XCTAssertEqual(hits, ["setPosition", "setPositions"])
    }
}
