import XCTest
import simd
@testable import ForgeCore

/// URDF(xacro) 로더 · 순기구학 · 형상 분석 · 자기충돌 검사.
///
/// 실제 `vendor/robotis-op2-common` 파일을 읽는다 (git 추적 대상이라 CI 에도 있다).
final class RobotModelTests: XCTestCase {

    // MARK: - Fixtures

    static let vendorDir: URL = {
        // …/app/ui/DarwinForge/Tests/ForgeCoreTests/RobotModelTests.swift → repo root.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("vendor/robotis-op2-common")
    }()

    static let model: RobotModel = {
        // swiftlint:disable:next force_try
        try! RobotModel.load(xacro: vendorDir.appendingPathComponent("urdf/robotis_op2.urdf.xacro"))
    }()

    static let shapes: [String: LinkShape] = {
        var out: [String: LinkShape] = [:]
        for link in model.links.values {
            guard let visual = link.visual else { continue }
            let url = vendorDir.appendingPathComponent("meshes/\(visual.meshName).stl")
            guard let data = try? Data(contentsOf: url),
                  let tris = try? MeshAnalysis.readBinarySTL(data) else { continue }
            out[link.name] = MeshAnalysis.shape(meshTriangles: tris, visual: visual)
        }
        return out
    }()

    private func assertEqual(_ a: SIMD3<Double>, _ b: SIMD3<Double>, accuracy: Double = 1e-9,
                             _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(simd_length(a - b), accuracy, "\(a) vs \(b) \(message)", file: file, line: line)
    }

    private func position(_ m: simd_double4x4) -> SIMD3<Double> {
        SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
    }

    // MARK: - xacro

    func testExpressionEvaluator() throws {
        let props = ["pi": 3.141592654]
        XCTAssertEqual(try XacroExpander.evaluate("-0.5*pi", properties: props), -1.570796327, accuracy: 1e-9)
        XCTAssertEqual(try XacroExpander.evaluate("33.0*pi/180.0", properties: props),
                       33.0 * 3.141592654 / 180.0, accuracy: 1e-12)
        XCTAssertEqual(try XacroExpander.evaluate("-pi*0.5", properties: props), -1.570796327, accuracy: 1e-9)
        XCTAssertEqual(try XacroExpander.evaluate("(1 + 2) * -3"), -9)
        XCTAssertEqual(try XacroExpander.evaluate("1e-3 * 2"), 0.002, accuracy: 1e-15)
        XCTAssertThrowsError(try XacroExpander.evaluate("unknown_name"))
        XCTAssertThrowsError(try XacroExpander.evaluate("1 +"))
        XCTAssertThrowsError(try XacroExpander.evaluate("1 / 0"))
        XCTAssertThrowsError(try XacroExpander.evaluate("sin(1)"))
    }

    func testSubstitutionKeepsStringArgumentsAndRosFind() throws {
        let out = try XacroExpander.substitute("${parent}", scope: ["parent": "body_link"], properties: [:])
        XCTAssertEqual(out, "body_link")
        let mixed = try XacroExpander.substitute("0 ${pi} ${0.5*pi}", scope: [:], properties: ["pi": 2])
        XCTAssertEqual(mixed, "0 2 1")
        let ros = try XacroExpander.substitute("$(find pkg)/urdf/x.xacro", scope: [:], properties: [:])
        XCTAssertEqual(ros, "$(find pkg)/urdf/x.xacro")
    }

    func testUnsupportedXacroFeatureFailsLoudly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xacro-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("r.xacro")
        try """
        <robot xmlns:xacro="http://ros.org/wiki/xacro" name="r">
          <xacro:if value="1"><link name="a"/></xacro:if>
        </robot>
        """.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try XacroExpander.expand(fileURL: file)) { error in
            XCTAssertEqual(error as? XacroExpander.Error, .unsupported("xacro:if"))
        }
        try """
        <robot xmlns:xacro="http://ros.org/wiki/xacro" name="r"><xacro:nope/></robot>
        """.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try XacroExpander.expand(fileURL: file)) { error in
            XCTAssertEqual(error as? XacroExpander.Error, .undefinedMacro("nope"))
        }
    }

    // MARK: - 모델 구조

    func testModelStructureMatchesOP2() {
        let m = Self.model
        XCTAssertEqual(m.name, "robotis_op2")
        XCTAssertEqual(m.rootLink, "base_link")
        XCTAssertEqual(m.joints.filter { $0.kind == .revolute }.count, 20)
        XCTAssertEqual(m.joints.filter { $0.kind == .fixed }.map(\.name).sorted(),
                       ["base_joint", "head_cam"])
        XCTAssertEqual(m.links.values.filter { $0.visual != nil }.count, 21)
        // 20 개 구동 관절이 전부 JointID 와 1:1 대응.
        for j in JointID.allCases {
            XCTAssertNotNil(m.joint(named: j.urdfJointName), "\(j)")
            XCTAssertEqual(JointID(urdfJointName: j.urdfJointName), j)
        }
        XCTAssertNil(JointID(urdfJointName: "head_cam"))
        // 부모가 항상 먼저.
        var seen: Set<String> = [m.rootLink]
        for j in m.orderedJoints {
            XCTAssertTrue(seen.contains(j.parent), "\(j.name) before its parent")
            seen.insert(j.child)
        }
    }

    func testKnownJointValues() throws {
        let m = Self.model
        let hipYaw = try XCTUnwrap(m.joint(named: "l_hip_yaw"))
        assertEqual(hipYaw.origin.xyz, SIMD3(-0.005, 0.037, -0.0907))
        assertEqual(hipYaw.axis, SIMD3(0, 0, -1))
        XCTAssertEqual(hipYaw.parent, "body_link")
        XCTAssertEqual(hipYaw.upper, 2.6179939, accuracy: 1e-9)

        let headTilt = try XCTUnwrap(m.joint(named: "head_tilt"))
        XCTAssertEqual(headTilt.origin.rpy.y, 33.0 * 3.141592654 / 180.0, accuracy: 1e-9)
        let lShoRoll = try XCTUnwrap(m.joint(named: "l_sho_roll"))
        XCTAssertEqual(lShoRoll.origin.rpy.x, 45.0 * 3.141592654 / 180.0, accuracy: 1e-9)
        let rShoRoll = try XCTUnwrap(m.joint(named: "r_sho_roll"))
        XCTAssertEqual(rShoRoll.origin.rpy.x, -45.0 * 3.141592654 / 180.0, accuracy: 1e-9)
        let rElbow = try XCTUnwrap(m.joint(named: "r_el"))
        XCTAssertEqual(rElbow.origin.rpy.y, -3.141592654 / 2, accuracy: 1e-9)
        assertEqual(rElbow.axis, SIMD3(0, -1, 0))
    }

    func testKnownVisualValues() throws {
        let m = Self.model
        let rShin = try XCTUnwrap(m.links["r_knee_link"]?.visual)
        XCTAssertEqual(rShin.meshName, "geo_op_right_shin")
        assertEqual(rShin.origin.xyz, SIMD3(0, 0, -0.093))
        assertEqual(rShin.scale, SIMD3(0.001, 0.001, 0.001))
        let lShin = try XCTUnwrap(m.links["l_knee_link"]?.visual)
        assertEqual(lShin.origin.xyz, .zero)
        let head = try XCTUnwrap(m.links["head_tilt_link"]?.visual)
        assertEqual(head.origin.rpy, SIMD3(0, 3.141592654, 0.5 * 3.141592654), accuracy: 1e-9)
        let neck = try XCTUnwrap(m.links["head_pan_link"]?.visual)
        assertEqual(neck.origin.xyz, SIMD3(0, 0, 0.03))
    }

    func testMassesComeFromUrdf() {
        let m = Self.model
        XCTAssertEqual(m.links["body_link"]?.mass, 0.975)
        XCTAssertEqual(m.links["head_tilt_link"]?.mass, 0.158)
        XCTAssertEqual(m.links["base_link"]?.mass, 0)
        // 21 개 링크 전부 질량 보유 (종전 오버레이는 11 개만 썼다).
        XCTAssertEqual(m.links.values.filter { $0.mass > 0 }.count, 21)
        XCTAssertEqual(m.totalMass, 3.1069, accuracy: 0.002)
    }

    // MARK: - 순기구학

    func testForwardKinematicsAtZeroPose() throws {
        let t = Self.model.linkTransforms()
        assertEqual(position(try XCTUnwrap(t["l_ank_roll_link"])),
                    SIMD3(-0.005, 0.037, -0.0907 - 0.0315 - 0.093 - 0.093))
        assertEqual(position(try XCTUnwrap(t["r_ank_roll_link"])),
                    SIMD3(-0.005, -0.037, -0.3082))
        assertEqual(position(try XCTUnwrap(t["head_pan_link"])), SIMD3(0, 0, 0.0205))
        XCTAssertEqual(position(try XCTUnwrap(t["head_cam_link"])).y, 0, accuracy: 1e-9)
        XCTAssertEqual(t.count, Self.model.links.count)
    }

    func testForwardKinematicsKneeBend() throws {
        // r_knee 축 (0,1,0) 로 +90° → 발목이 무릎 기준 (0,0,-0.093) 에서 (-0.093,0,0) 으로.
        let zero = Self.model.linkTransforms()
        let bent = Self.model.linkTransforms(angles: ["r_knee": .pi / 2])
        let knee = position(try XCTUnwrap(zero["r_knee_link"]))
        assertEqual(position(try XCTUnwrap(bent["r_knee_link"])), knee)
        assertEqual(position(try XCTUnwrap(bent["r_ank_pitch_link"])),
                    knee + SIMD3(-0.093, 0, 0), accuracy: 1e-9)
        // 다른 다리는 영향 없음.
        assertEqual(position(try XCTUnwrap(bent["l_ank_roll_link"])),
                    position(try XCTUnwrap(zero["l_ank_roll_link"])))
    }

    func testPoseToUrdfAngles() {
        let pose = RobotPose.center.with(.rKnee, raw: 2048 + 1024)
        let angles = pose.urdfJointAngles
        XCTAssertEqual(angles.count, 20)
        XCTAssertEqual(angles["r_knee"] ?? 0, pose.radians(.rKnee), accuracy: 1e-12)
        XCTAssertEqual(angles["l_knee"] ?? 1, 0, accuracy: 1e-12)
    }

    // MARK: - 형상 분석

    private func cubeTriangles(center: SIMD3<Double>, half: SIMD3<Double>) -> [SIMD3<Double>] {
        func v(_ x: Double, _ y: Double, _ z: Double) -> SIMD3<Double> {
            center + SIMD3(x, y, z) * half
        }
        // 바깥을 향하는 12 개 삼각형.
        let quads: [[SIMD3<Double>]] = [
            [v(-1,-1,-1), v(-1, 1,-1), v( 1, 1,-1), v( 1,-1,-1)],   // -z
            [v(-1,-1, 1), v( 1,-1, 1), v( 1, 1, 1), v(-1, 1, 1)],   // +z
            [v(-1,-1,-1), v( 1,-1,-1), v( 1,-1, 1), v(-1,-1, 1)],   // -y
            [v(-1, 1,-1), v(-1, 1, 1), v( 1, 1, 1), v( 1, 1,-1)],   // +y
            [v(-1,-1,-1), v(-1,-1, 1), v(-1, 1, 1), v(-1, 1,-1)],   // -x
            [v( 1,-1,-1), v( 1, 1,-1), v( 1, 1, 1), v( 1,-1, 1)],   // +x
        ]
        return quads.flatMap { q in [q[0], q[1], q[2], q[0], q[2], q[3]] }
    }

    func testVolumeCentroidOfOffsetBox() {
        let tris = cubeTriangles(center: SIMD3(5, -2, 1), half: SIMD3(1, 2, 3))
        let (volume, centroid) = MeshAnalysis.volumeCentroid(triangles: tris)
        XCTAssertEqual(volume, 48, accuracy: 1e-9)
        assertEqual(centroid, SIMD3(5, -2, 1), accuracy: 1e-9)
    }

    func testPrincipalAxesFindElongatedDirection() {
        let dir = simd_normalize(SIMD3<Double>(1, 1, 0))
        var pts: [SIMD3<Double>] = []
        for i in -20...20 {
            let t = Double(i) * 0.1
            pts.append(dir * t + SIMD3(0, 0, 0.01 * Double(i % 3)))
            pts.append(dir * t + simd_cross(dir, SIMD3(0, 0, 1)) * 0.02 * Double(i % 2))
        }
        let axes = MeshAnalysis.principalAxes(points: pts)
        // 열들이 정규 직교.
        XCTAssertEqual(simd_determinant(axes), 1, accuracy: 1e-9)
        let alignments = [axes.columns.0, axes.columns.1, axes.columns.2].map { abs(simd_dot($0, dir)) }
        XCTAssertGreaterThan(alignments.max() ?? 0, 0.999, "한 축이 길쭉한 방향과 나란해야 함")
    }

    func testOrientedBoxOverlap() {
        let unit = OrientedBox(center: .zero, axes: matrix_identity_double3x3,
                               halfExtents: SIMD3(1, 1, 1))
        var other = unit
        other.center = SIMD3(1.5, 0, 0)
        XCTAssertEqual(OrientedBox.overlapDepth(unit, other), 0.5, accuracy: 1e-12)
        other.center = SIMD3(3, 0, 0)
        XCTAssertEqual(OrientedBox.overlapDepth(unit, other), -1, accuracy: 1e-12)

        // 45° 돌린 상자: 모서리가 면 쪽으로 √2 만큼 뻗는다.
        let rot = simd_double3x3(simd_quatd(angle: .pi / 4, axis: SIMD3(0, 0, 1)))
        var turned = OrientedBox(center: SIMD3(2.3, 0, 0), axes: rot, halfExtents: SIMD3(1, 1, 1))
        XCTAssertGreaterThan(OrientedBox.overlapDepth(unit, turned), 0, "1 + √2 > 2.3")
        turned.center = SIMD3(2.5, 0, 0)
        XCTAssertLessThan(OrientedBox.overlapDepth(unit, turned), 0, "1 + √2 < 2.5")

        // 축 정렬 AABB 로는 겹쳐 보이지만 실제로는 떨어진 경우 — 교차축(edge×edge) 필요.
        let a = OrientedBox(center: .zero, axes: matrix_identity_double3x3,
                            halfExtents: SIMD3(1, 1, 1))
        let tilt = simd_double3x3(simd_quatd(angle: .pi / 4, axis: simd_normalize(SIMD3(1, 1, 0))))
        let b = OrientedBox(center: SIMD3(1.9, 1.9, 1.9), axes: tilt, halfExtents: SIMD3(1, 1, 1))
        XCTAssertEqual(OrientedBox.overlapDepth(a, b) > 0, OrientedBox.overlapDepth(b, a) > 0,
                       "대칭이어야 함")
    }

    func testBoxTransformIsRigid() {
        let box = OrientedBox(center: SIMD3(1, 0, 0), axes: matrix_identity_double3x3,
                              halfExtents: SIMD3(0.1, 0.2, 0.3))
        let m = RobotModel.Pose3(xyz: SIMD3(0, 0, 5), rpy: SIMD3(0, 0, .pi / 2)).matrix
        let moved = box.transformed(by: m)
        assertEqual(moved.center, SIMD3(0, 1, 5), accuracy: 1e-12)
        XCTAssertEqual(moved.volume, box.volume, accuracy: 1e-15)
        XCTAssertEqual(moved.halfExtents, box.halfExtents)
    }

    func testReadBinarySTLRejectsLyingHeader() {
        var data = Data(count: 84)
        data.replaceSubrange(80..<84, with: [0xFF, 0xFF, 0xFF, 0x7F])   // 면 21억 개라고 주장
        XCTAssertThrowsError(try MeshAnalysis.readBinarySTL(data)) { error in
            XCTAssertEqual(error as? MeshAnalysis.Error, .truncated)
        }
        XCTAssertThrowsError(try MeshAnalysis.readBinarySTL(Data(count: 10)))
    }

    // MARK: - 실제 mesh 기반

    func testEveryLinkWithMeshGetsAShape() throws {
        let shapes = Self.shapes
        XCTAssertEqual(shapes.count, 21, "vendor mesh 21 개 전부 분석돼야 함")
        for (name, shape) in shapes {
            XCTAssertGreaterThan(shape.box.volume, 1e-7, name)
            // 링크는 손바닥 크기 — 0.5 mm 보다 크고 25 cm 보다 작다.
            XCTAssertLessThan(simd_reduce_max(shape.box.halfExtents), 0.125, name)
            XCTAssertGreaterThan(simd_reduce_max(shape.box.halfExtents), 0.005, name)
            // 질량 중심은 상자 안.
            let local = shape.box.axes.transpose * (shape.centroid - shape.box.center)
            XCTAssertTrue(abs(local.x) <= shape.box.halfExtents.x + 1e-6
                       && abs(local.y) <= shape.box.halfExtents.y + 1e-6
                       && abs(local.z) <= shape.box.halfExtents.z + 1e-6, name)
        }
    }

    func testCenterOfMassIsPlausibleAndLeftRightSymmetric() throws {
        let com = try XCTUnwrap(Self.model.centerOfMass(shapes: Self.shapes))
        // 중립 자세: 좌우 대칭이라 y≈0, 골반 위·어깨 아래.
        XCTAssertEqual(com.y, 0, accuracy: 0.004)
        XCTAssertLessThan(com.z, 0.02)
        XCTAssertGreaterThan(com.z, -0.20)
        XCTAssertEqual(com.x, 0, accuracy: 0.03)
        // 오른팔만 옆으로 들면 무게중심이 오른쪽(-y)으로.
        let raised = try XCTUnwrap(Self.model.centerOfMass(
            angles: ["r_sho_roll": -1.2], shapes: Self.shapes))
        let other = try XCTUnwrap(Self.model.centerOfMass(
            angles: ["r_sho_roll": 1.2], shapes: Self.shapes))
        XCTAssertNotEqual(raised.y, other.y, accuracy: 0.001)
    }

    func testNeutralPoseHasNoSelfCollision() {
        let checker = SelfCollisionChecker(model: Self.model, shapes: Self.shapes)
        XCTAssertEqual(checker.collisions(angles: [:]), [])
        XCTAssertEqual(checker.collisions(angles: RobotPose.center.urdfJointAngles), [])
    }

    func testDiagnosticsDump() {
        // 진단 출력 — 실패 조건 없음. 형상/제외 쌍을 눈으로 확인하기 위함.
        let checker = SelfCollisionChecker(model: Self.model, shapes: Self.shapes)
        print("== shapes ==")
        for name in Self.shapes.keys.sorted() {
            let s = Self.shapes[name]!
            let h = s.box.halfExtents * 2000
            print(String(format: "%-18@ box %5.1f x %5.1f x %5.1f mm  volCentroid=%@  aligned=%@",
                         name as NSString, h.x, h.y, h.z,
                         s.centroidFromVolume ? "yes" : "NO",
                         s.box.axes == matrix_identity_double3x3 ? "link" : "pca"))
        }
        print("== ignored non-adjacent pairs at neutral ==")
        let names = Self.shapes.keys.sorted()
        for i in 0..<names.count {
            for j in (i + 1)..<names.count
            where checker.isIgnored(names[i], names[j]) && !Self.model.areAdjacent(names[i], names[j]) {
                print("  \(names[i]) ~ \(names[j])")
            }
        }
        print("com(neutral) =", Self.model.centerOfMass(shapes: Self.shapes) ?? .zero)
    }
}
