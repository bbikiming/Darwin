import ForgeCore
import SceneKit
import XCTest
import simd
@testable import DarwinForgeUI

/// URDF 기반 리그 · 무게중심 · 자기충돌 표시.
///
/// 모델은 vendor 원본에서 직접 읽는다 — `swift test` 번들에 STL 이 없는 환경(CI)에서도
/// 형상 분석까지 검증하기 위함.
final class RobotModelRigTests: XCTestCase {

    static let vendorDir: URL = {
        // …/app/ui/DarwinForge/Tests/DarwinForgeUITests/Visualization/<this> → repo root.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<7 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("vendor/robotis-op2-common")
    }()

    static let loaded: BundledRobotModel.Loaded = {
        BundledRobotModel.load(
            xacro: vendorDir.appendingPathComponent("urdf/robotis_op2.urdf.xacro"),
            meshURL: { vendorDir.appendingPathComponent("meshes/\($0).stl") })!
    }()

    private func worldPosition(_ node: SCNNode?) -> SIMD3<Double>? {
        guard let p = node?.worldPosition else { return nil }
        return SIMD3(Double(p.x), Double(p.y), Double(p.z))
    }

    /// 발목을 중립으로 둔 자세 — 내장 리그는 발목이 고정이라 그 조건에서만 비교 가능.
    private func anklesNeutral(_ pose: RobotPose) -> RobotPose {
        var p = pose
        for j in [JointID.lAnklePitch, .rAnklePitch, .lAnkleRoll, .rAnkleRoll] {
            p = p.with(j, raw: 2048)
        }
        return p
    }

    // MARK: - 번들 사본 = vendor 원본

    func testBundledUrdfMatchesVendorByteForByte() throws {
        let vendorUrdf = Self.vendorDir.appendingPathComponent("urdf")
        let files = try FileManager.default.contentsOfDirectory(atPath: vendorUrdf.path)
            .filter { $0.hasSuffix(".xacro") }
        XCTAssertEqual(files.count, 9)
        // 소스 트리의 Resources/URDF (번들 원본) 과 비교 — 번들 탐색에 의존하지 않는다.
        var resources = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { resources.deleteLastPathComponent() }
        resources.appendPathComponent("Sources/DarwinForgeUI/Resources/URDF")
        for f in files {
            let a = try Data(contentsOf: vendorUrdf.appendingPathComponent(f))
            let b = try Data(contentsOf: resources.appendingPathComponent(f))
            XCTAssertEqual(a, b, "\(f) 가 vendor 원본과 다름 — vendor 에서 다시 복사할 것")
        }
    }

    func testBundledModelLoads() throws {
        // `swift test` 는 SwiftPM 리소스 번들을 못 찾는 환경이 있다(STL 도 마찬가지) —
        // 그때는 건너뛰고, 번들 경로 자체는 앱 실행으로 확인한다.
        try XCTSkipIf(SafeResourceBundle.url(forResource: "robotis_op2.urdf",
                                             withExtension: "xacro",
                                             subdirectory: "URDF") == nil,
                      "리소스 번들을 찾을 수 없는 테스트 환경")
        let bundled = try XCTUnwrap(BundledRobotModel.op2, "번들 URDF 로드 실패")
        XCTAssertEqual(bundled.model.joints.count, Self.loaded.model.joints.count)
        XCTAssertEqual(bundled.model.totalMass, Self.loaded.model.totalMass, accuracy: 1e-12)
    }

    // MARK: - 리그 동등성 (URDF 경로 vs 내장 값)

    func testUrdfRigMatchesBuiltInRigAtEveryJoint() throws {
        let urdfRig = try MeshRig(model: Self.loaded)
        urdfRig.groundsFeet = false     // 내장 리그는 고정 높이 — 같은 조건에서 비교.
        let builtIn = try MeshRig(model: nil)
        XCTAssertEqual(urdfRig.buildSource, .urdf)
        XCTAssertEqual(builtIn.buildSource, .builtIn)

        let custom = RobotPose.center
            .with(.lShoulderPitch, raw: 2700).with(.rShoulderRoll, raw: 1700)
            .with(.lElbow, raw: 1500).with(.rHipYaw, raw: 2200).with(.lHipRoll, raw: 1950)
            .with(.rHipPitch, raw: 1700).with(.lKnee, raw: 1500)
            .with(.headPan, raw: 2400).with(.headTilt, raw: 1900)
        let poses: [(String, RobotPose)] = [
            ("center", .center), ("tPose", anklesNeutral(.tPose)),
            ("idle", anklesNeutral(.idle)), ("walkReady", anklesNeutral(.walkReady)),
            ("custom", custom),
        ]
        // 내장 리그가 구동하는 16 관절 (발목 4 개는 내장 리그에 anchor 가 없다).
        let shared = JointID.allCases.filter { builtIn.jointAnchor($0) != nil }
        XCTAssertEqual(shared.count, 16)

        for (name, pose) in poses {
            urdfRig.apply(pose: pose)
            builtIn.apply(pose: pose)
            for j in shared {
                let a = try XCTUnwrap(urdfRig.jointAnchor(j)).simdWorldTransform
                let b = try XCTUnwrap(builtIn.jointAnchor(j)).simdWorldTransform
                for c in 0..<4 {
                    XCTAssertLessThan(simd_reduce_max(simd_abs(a[c] - b[c])), 1e-4,
                                      "\(name) \(j) column \(c)")
                }
            }
            for side in FootSide.allCases {
                let a = try XCTUnwrap(worldPosition(urdfRig.footNode(side)))
                let b = try XCTUnwrap(worldPosition(builtIn.footNode(side)))
                XCTAssertLessThan(simd_length(a - b), 1e-4, "\(name) foot \(side)")
            }
        }
        for j in shared {
            let a = try XCTUnwrap(urdfRig.jointAxisDirection(j))
            let b = try XCTUnwrap(builtIn.jointAxisDirection(j))
            XCTAssertEqual(Double(a.x), Double(b.x), accuracy: 1e-6, "\(j)")
            XCTAssertEqual(Double(a.y), Double(b.y), accuracy: 1e-6, "\(j)")
            XCTAssertEqual(Double(a.z), Double(b.z), accuracy: 1e-6, "\(j)")
        }
    }

    func testUrdfRigDrivesAllTwentyJointsIncludingAnkles() throws {
        let rig = try MeshRig(model: Self.loaded)
        for j in JointID.allCases {
            XCTAssertNotNil(rig.jointAnchor(j), "\(j)")
            XCTAssertNotNil(rig.jointAxisDirection(j), "\(j)")
        }
        // 발목 pitch 를 움직이면 발 anchor 의 자세가 바뀐다 (내장 리그에선 고정이었다).
        rig.apply(pose: .center)
        let before = try XCTUnwrap(rig.footNode(.left)).simdWorldTransform
        rig.apply(pose: RobotPose.center.with(.lAnklePitch, raw: 2048 + 400))
        let after = try XCTUnwrap(rig.footNode(.left)).simdWorldTransform
        XCTAssertGreaterThan(simd_reduce_max(simd_abs(before.columns.0 - after.columns.0)), 0.05)
        // 반대쪽 발은 그대로.
        rig.apply(pose: .center)
        let rBefore = try XCTUnwrap(rig.footNode(.right)).simdWorldTransform
        rig.apply(pose: RobotPose.center.with(.lAnklePitch, raw: 2048 + 400))
        let rAfter = try XCTUnwrap(rig.footNode(.right)).simdWorldTransform
        XCTAssertLessThan(simd_reduce_max(simd_abs(rBefore.columns.0 - rAfter.columns.0)), 1e-6)
    }

    func testAnklesBringFeetCloserToLevelAtWalkReady() throws {
        // 보행 준비 자세: 몸통을 세워 그리면 발은 골반 offset 만큼만 기운다. 발목을
        // 고정으로 그리던 종전 리그보다 수평에 가까워야 한다 (부호가 틀렸다면 훨씬 벌어진다).
        func footTilt(_ rig: MeshRig) throws -> Double {
            rig.apply(pose: .walkReady)
            let t = try XCTUnwrap(rig.footNode(.right)).simdWorldTransform
            // 발 frame 의 +Z(URDF 위쪽)가 scene +Y(위)와 이루는 각.
            let up = simd_normalize(SIMD3(Double(t.columns.2.x), Double(t.columns.2.y), Double(t.columns.2.z)))
            return acos(max(-1, min(1, up.y))) * 180 / .pi
        }
        let modelled = try footTilt(MeshRig(model: Self.loaded))
        let fixed = try footTilt(MeshRig(model: nil))
        XCTAssertLessThan(modelled, 16, "발목 반영 시 발 기울기 \(modelled)°")
        XCTAssertLessThan(modelled, fixed, "발목 반영(\(modelled)°)이 고정(\(fixed)°)보다 수평에 가까워야 함")
    }

    // MARK: - 무게중심

    func testCenterOfMassUsesModelAndStaysInsideTheBody() throws {
        let rig = try MeshRig(model: Self.loaded)
        rig.apply(pose: .center)
        let com = try XCTUnwrap(CoMSupportOverlay.centerOfMass(rig: rig, pose: .center,
                                                               model: Self.loaded))
        // scene: X 좌우, Y 위. 중립 자세는 좌우 대칭 → x≈0, 발(≈0)과 어깨(≈0.27) 사이.
        XCTAssertEqual(Double(com.x), 0, accuracy: 0.004)
        XCTAssertGreaterThan(Double(com.y), 0.08)
        XCTAssertLessThan(Double(com.y), 0.26)

        // 모델 frame 변환이 맞는지: 모델 좌표 CoM 을 직접 옮긴 값과 같아야 한다.
        let c = try XCTUnwrap(Self.loaded.model.centerOfMass(
            angles: RobotPose.center.urdfJointAngles, shapes: Self.loaded.shapes))
        let direct = try XCTUnwrap(rig.modelFrameNode)
            .convertPosition(SCNVector3(c.x, c.y, c.z), to: nil)
        XCTAssertEqual(Double(com.y), Double(direct.y), accuracy: 1e-9)

        // 오른팔을 옆으로 들면 무게중심이 그쪽으로 움직인다.
        let raisedPose = RobotPose.center.with(.rShoulderRoll, raw: 2048 - 900)
        rig.apply(pose: raisedPose)
        let raised = try XCTUnwrap(CoMSupportOverlay.centerOfMass(rig: rig, pose: raisedPose,
                                                                  model: Self.loaded))
        XCTAssertGreaterThan(abs(Double(raised.x) - Double(com.x)), 0.001)
    }

    func testCenterOfMassFallsBackWithoutModel() throws {
        let rig = try MeshRig(model: nil)
        rig.apply(pose: .center)
        let approx = try XCTUnwrap(CoMSupportOverlay.centerOfMass(rig: rig, pose: .center, model: nil))
        XCTAssertGreaterThan(Double(approx.y), 0.05)
        XCTAssertLessThan(Double(approx.y), 0.30)
    }

    // MARK: - 자기충돌

    func testStandardPosesRaiseNoCollisionAlarm() {
        let poses: [(String, RobotPose)] = [
            ("center", .center), ("walkReady", .walkReady), ("idle", .idle), ("tPose", .tPose),
        ]
        for (name, pose) in poses {
            let hits = Self.loaded.collision.collisions(angles: pose.urdfJointAngles)
            XCTAssertEqual(hits, [], "\(name): \(hits.map { "\($0.linkA)~\($0.linkB) \(Int($0.depth * 1000))mm" })")
        }
    }

    func testCrossedLegsAreDetected() {
        // 한쪽 hip roll 을 크게 돌리면 어느 한 방향에서는 다리가 반대쪽 다리를 파고든다.
        func leftRightHits(_ raw: Int) -> [SelfCollisionChecker.Collision] {
            let pose = RobotPose.center.with(.lHipRoll, raw: raw)
            return Self.loaded.collision.collisions(angles: pose.urdfJointAngles).filter {
                ($0.linkA.hasPrefix("l_") && $0.linkB.hasPrefix("r_"))
                    || ($0.linkA.hasPrefix("r_") && $0.linkB.hasPrefix("l_"))
            }
        }
        let inward = leftRightHits(2048 + 450), outward = leftRightHits(2048 - 450)
        XCTAssertTrue(inward.isEmpty != outward.isEmpty,
                      "한 방향만 교차해야 함 (in=\(inward.count), out=\(outward.count))")
        let hits = inward.isEmpty ? outward : inward
        XCTAssertGreaterThan(hits.first?.depth ?? 0, Self.loaded.collision.margin)
    }

    func testArmThroughTorsoIsDetected() {
        // 팔꿈치를 굽힌 채 어깨를 안쪽으로 돌리면 아래팔이 몸통을 관통한다.
        var found = false
        for roll in stride(from: -1200, through: 1200, by: 200) {
            for elbow in stride(from: -1200, through: 1200, by: 400) {
                let pose = RobotPose.center
                    .with(.lShoulderRoll, raw: 2048 + roll).with(.lElbow, raw: 2048 + elbow)
                let hits = Self.loaded.collision.collisions(angles: pose.urdfJointAngles)
                if hits.contains(where: { [$0.linkA, $0.linkB].contains("l_el_link")
                                       && [$0.linkA, $0.linkB].contains("body_link") }) {
                    found = true
                }
            }
        }
        XCTAssertTrue(found, "아래팔-몸통 충돌이 어떤 자세에서도 잡히지 않음")
    }

    func testCollidingLinksAreTintedAndCleared() throws {
        let rig = try MeshRig(model: Self.loaded,
                              meshURL: { Self.vendorDir.appendingPathComponent("meshes/\($0).stl") })
        XCTAssertEqual(rig.stlLoadFailureCount, 0, "vendor mesh 21 개 전부 로드돼야 함")
        let anchor = try XCTUnwrap(rig.jointAnchor(.lKnee))
        let mesh = try XCTUnwrap(anchor.childNodes.first(where: { $0.geometry != nil }))
        let material = try XCTUnwrap(mesh.geometry?.firstMaterial)
        rig.setCollidingLinks(["l_knee_link", "body_link"])
        XCTAssertEqual(material.emission.contents as? NSColor, EmissionState.collision.emissionColor)
        // collision 은 highlight·warn 보다 우선.
        rig.highlight(.lKnee)
        rig.setEmissionState(.lKnee, .warn95)
        XCTAssertEqual(material.emission.contents as? NSColor, EmissionState.collision.emissionColor)
        // 해제하면 아래 채널(warn95)이 다시 보인다.
        rig.setCollidingLinks([])
        XCTAssertEqual(material.emission.contents as? NSColor, EmissionState.warn95.emissionColor)
    }

    func testOverlayLayerReportsCollisionsOnlyWhenEnabled() throws {
        let rig = try MeshRig(model: Self.loaded)
        let layer = RobotOverlayLayer()
        // 다리를 교차시킨 자세 (testCrossedLegsAreDetected 와 같은 탐색).
        let crossed = [2048 + 450, 2048 - 450]
            .map { RobotPose.center.with(.lHipRoll, raw: $0) }
            .first { !Self.loaded.collision.collisions(angles: $0.urdfJointAngles).isEmpty }
        let pose = try XCTUnwrap(crossed)
        rig.apply(pose: pose)

        layer.update(overlays: [], pose: pose, highlight: nil, data: nil, rig: rig,
                     model: Self.loaded)
        XCTAssertTrue(layer.lastCollisions.isEmpty, "토글이 꺼져 있으면 계산하지 않는다")
        layer.update(overlays: [.selfCollision], pose: pose, highlight: nil, data: nil, rig: rig,
                     model: Self.loaded)
        XCTAssertFalse(layer.lastCollisions.isEmpty)
        // 정상 자세로 돌아오면 사라진다.
        rig.apply(pose: .walkReady)
        layer.update(overlays: [.selfCollision], pose: .walkReady, highlight: nil, data: nil,
                     rig: rig, model: Self.loaded)
        XCTAssertTrue(layer.lastCollisions.isEmpty)
        rig.apply(pose: pose)
        layer.update(overlays: [.selfCollision], pose: pose, highlight: nil, data: nil, rig: rig,
                     model: Self.loaded)
        layer.update(overlays: [], pose: pose, highlight: nil, data: nil, rig: rig,
                     model: Self.loaded)
        XCTAssertTrue(layer.lastCollisions.isEmpty, "끄면 표시도 지운다")
    }
}
