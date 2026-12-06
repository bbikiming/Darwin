import Foundation
import simd

/// URDF 에서 읽은 로봇 기구 모델 — 링크·관절·질량·시각 mesh 의 **단일 진실 원천**.
///
/// 뷰어(리그 구성), 무게중심 계산, 자기충돌 검사가 모두 이 값 하나를 본다. 좌표계는
/// URDF 그대로(ROS REP-103: X 전방 · Y 좌 · Z 상, 단위 m · rad).
public struct RobotModel: Sendable {

    /// 위치 + 고정축 roll/pitch/yaw (URDF `origin`). 회전 = Rz(yaw)·Ry(pitch)·Rx(roll).
    public struct Pose3: Sendable, Equatable {
        public var xyz: SIMD3<Double>
        public var rpy: SIMD3<Double>

        public static let identity = Pose3(xyz: .zero, rpy: .zero)

        public init(xyz: SIMD3<Double>, rpy: SIMD3<Double>) {
            self.xyz = xyz
            self.rpy = rpy
        }

        public var matrix: simd_double4x4 {
            let q = simd_quatd(angle: rpy.z, axis: [0, 0, 1])
                * simd_quatd(angle: rpy.y, axis: [0, 1, 0])
                * simd_quatd(angle: rpy.x, axis: [1, 0, 0])
            var m = simd_double4x4(q)
            m.columns.3 = SIMD4(xyz.x, xyz.y, xyz.z, 1)
            return m
        }
    }

    /// 링크의 시각 mesh (`<visual>`).
    public struct Visual: Sendable, Equatable {
        /// 확장자 없는 mesh 파일 이름 (예: `geo_op_left_thigh`).
        public var meshName: String
        /// 링크 frame 에서 mesh frame 으로의 변환.
        public var origin: Pose3
        public var scale: SIMD3<Double>
    }

    public struct Link: Sendable, Equatable {
        public var name: String
        /// kg. `<inertial>` 이 없으면 0.
        public var mass: Double
        /// 링크 frame 에서 본 질량 중심. ROBOTIS URDF 는 전부 원점(placeholder)이라
        /// 실제 계산에는 `LinkShape.centroid`(mesh 부피 중심)를 우선한다.
        public var inertialOrigin: Pose3
        public var visual: Visual?
    }

    public enum JointKind: String, Sendable, Equatable {
        case revolute, continuous, prismatic, fixed, floating, planar
    }

    public struct Joint: Sendable, Equatable {
        public var name: String
        public var kind: JointKind
        public var parent: String
        public var child: String
        /// 부모 링크 frame → 관절 frame.
        public var origin: Pose3
        /// 관절 frame 에서의 회전축(단위 벡터). fixed 는 의미 없음.
        public var axis: SIMD3<Double>
        public var lower: Double
        public var upper: Double
        public var velocity: Double
        public var effort: Double
    }

    public enum Error: Swift.Error, CustomStringConvertible, Equatable {
        case malformed(String)
        case noRootLink
        case multipleRootLinks([String])

        public var description: String {
            switch self {
            case .malformed(let m): return "URDF malformed: \(m)"
            case .noRootLink: return "URDF has no root link"
            case .multipleRootLinks(let l): return "URDF has multiple root links: \(l)"
            }
        }
    }

    public let name: String
    public let links: [String: Link]
    /// 문서 순서 (부모가 자식보다 먼저 나온다는 보장은 없음 — 순회는 `orderedJoints`).
    public let joints: [Joint]
    public let rootLink: String
    /// 루트에서부터 깊이 우선 순서 — 부모 관절이 항상 먼저.
    public let orderedJoints: [Joint]

    private let jointsByParent: [String: [Joint]]
    private let jointByName: [String: Joint]
    private let jointByChild: [String: Joint]

    public init(name: String, links: [Link], joints: [Joint]) throws {
        self.name = name
        self.links = Dictionary(links.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        self.joints = joints

        for j in joints {
            guard self.links[j.parent] != nil else {
                throw Error.malformed("joint '\(j.name)' parent '\(j.parent)' is not a link")
            }
            guard self.links[j.child] != nil else {
                throw Error.malformed("joint '\(j.name)' child '\(j.child)' is not a link")
            }
        }
        let children = Set(joints.map(\.child))
        guard children.count == joints.count else {
            throw Error.malformed("a link has more than one parent joint")
        }
        let roots = links.map(\.name).filter { !children.contains($0) }.sorted()
        guard let root = roots.first else { throw Error.noRootLink }
        guard roots.count == 1 else { throw Error.multipleRootLinks(roots) }
        self.rootLink = root

        var byParent: [String: [Joint]] = [:]
        for j in joints { byParent[j.parent, default: []].append(j) }
        self.jointsByParent = byParent
        self.jointByName = Dictionary(joints.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        self.jointByChild = Dictionary(joints.map { ($0.child, $0) }, uniquingKeysWith: { a, _ in a })

        // 루트로부터의 깊이 — 부모 관절이 항상 자식보다 먼저 오도록 정렬한다.
        // 링크마다 부모 관절이 하나뿐이므로, 루트에서 닿지 않는 링크가 있으면
        // (끊긴 가지 또는 고리) 여기서 걸러진다.
        var depth: [String: Int] = [root: 0]
        var changed = true
        while changed {
            changed = false
            for j in joints where depth[j.child] == nil {
                if let d = depth[j.parent] { depth[j.child] = d + 1; changed = true }
            }
        }
        guard depth.count == self.links.count else {
            throw Error.malformed("some links are not reachable from root '\(root)'")
        }
        self.orderedJoints = joints.enumerated()
            .sorted { a, b in
                let da = depth[a.element.child] ?? 0, db = depth[b.element.child] ?? 0
                return da != db ? da < db : a.offset < b.offset
            }
            .map(\.element)
    }

    // MARK: - Queries

    public func joint(named name: String) -> Joint? { jointByName[name] }

    /// 이 링크를 자식으로 갖는 관절(루트 링크는 nil).
    public func parentJoint(ofLink link: String) -> Joint? { jointByChild[link] }

    public func childJoints(ofLink link: String) -> [Joint] { jointsByParent[link] ?? [] }

    /// 전체 질량 (kg).
    public var totalMass: Double { links.values.reduce(0) { $0 + $1.mass } }

    /// 순기구학 — 각 링크 frame 의 루트 링크 기준 변환.
    ///
    /// - Parameter angles: 관절 이름 → 각도(rad). 없는 관절은 0.
    public func linkTransforms(angles: [String: Double] = [:]) -> [String: simd_double4x4] {
        var out: [String: simd_double4x4] = [rootLink: matrix_identity_double4x4]
        out.reserveCapacity(links.count)
        for j in orderedJoints {
            guard let parent = out[j.parent] else { continue }
            var t = parent * j.origin.matrix
            if j.kind == .revolute || j.kind == .continuous {
                let a = angles[j.name] ?? 0
                if a != 0, simd_length_squared(j.axis) > 0 {
                    t = t * simd_double4x4(simd_quatd(angle: a, axis: simd_normalize(j.axis)))
                }
            }
            out[j.child] = t
        }
        return out
    }

    /// 부모-자식으로 직접 이어진 링크 쌍인가 (자기충돌 검사 제외 대상).
    public func areAdjacent(_ a: String, _ b: String) -> Bool {
        jointByChild[a]?.parent == b || jointByChild[b]?.parent == a
    }
}

// MARK: - URDF parsing

extension RobotModel {

    /// xacro 파일에서 로드 (include·macro 전개 포함).
    public static func load(xacro url: URL) throws -> RobotModel {
        try RobotModel(urdf: XacroExpander.expand(fileURL: url))
    }

    /// 전개된 URDF `<robot>` 요소에서 생성.
    public init(urdf robot: XMLElement) throws {
        let name = robot.attribute(forName: "name")?.stringValue ?? "robot"
        var links: [Link] = []
        var joints: [Joint] = []

        for el in robot.elements(forName: "link") {
            guard let linkName = el.attribute(forName: "name")?.stringValue else {
                throw Error.malformed("link without name")
            }
            var mass = 0.0
            var inertialOrigin = Pose3.identity
            if let inertial = el.elements(forName: "inertial").first {
                if let m = inertial.elements(forName: "mass").first?
                    .attribute(forName: "value")?.stringValue {
                    guard let v = Double(m), v >= 0, v.isFinite else {
                        throw Error.malformed("link '\(linkName)' has invalid mass '\(m)'")
                    }
                    mass = v
                }
                inertialOrigin = try Self.pose(inertial.elements(forName: "origin").first,
                                               context: "link '\(linkName)' inertial")
            }
            var visual: Visual?
            if let v = el.elements(forName: "visual").first,
               let mesh = v.elements(forName: "geometry").first?.elements(forName: "mesh").first,
               let file = mesh.attribute(forName: "filename")?.stringValue {
                let base = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
                let scale = try Self.vector(mesh.attribute(forName: "scale")?.stringValue,
                                            default: SIMD3(1, 1, 1),
                                            context: "link '\(linkName)' mesh scale")
                visual = Visual(meshName: base,
                                origin: try Self.pose(v.elements(forName: "origin").first,
                                                      context: "link '\(linkName)' visual"),
                                scale: scale)
            }
            links.append(Link(name: linkName, mass: mass,
                              inertialOrigin: inertialOrigin, visual: visual))
        }

        for el in robot.elements(forName: "joint") {
            guard let jointName = el.attribute(forName: "name")?.stringValue else {
                throw Error.malformed("joint without name")
            }
            let typeText = el.attribute(forName: "type")?.stringValue ?? ""
            guard let kind = JointKind(rawValue: typeText) else {
                throw Error.malformed("joint '\(jointName)' has unknown type '\(typeText)'")
            }
            guard let parent = el.elements(forName: "parent").first?
                    .attribute(forName: "link")?.stringValue,
                  let child = el.elements(forName: "child").first?
                    .attribute(forName: "link")?.stringValue else {
                throw Error.malformed("joint '\(jointName)' missing parent/child")
            }
            let axis = try Self.vector(
                el.elements(forName: "axis").first?.attribute(forName: "xyz")?.stringValue,
                default: SIMD3(1, 0, 0), context: "joint '\(jointName)' axis")
            if kind == .revolute || kind == .continuous || kind == .prismatic {
                guard simd_length(axis) > 1e-9 else {
                    throw Error.malformed("joint '\(jointName)' has zero axis")
                }
            }
            let limit = el.elements(forName: "limit").first
            func number(_ key: String) throws -> Double {
                guard let s = limit?.attribute(forName: key)?.stringValue else { return 0 }
                guard let v = Double(s), v.isFinite else {
                    throw Error.malformed("joint '\(jointName)' limit \(key)='\(s)'")
                }
                return v
            }
            joints.append(Joint(
                name: jointName, kind: kind, parent: parent, child: child,
                origin: try Self.pose(el.elements(forName: "origin").first,
                                      context: "joint '\(jointName)'"),
                axis: simd_length(axis) > 1e-9 ? simd_normalize(axis) : axis,
                lower: try number("lower"), upper: try number("upper"),
                velocity: try number("velocity"), effort: try number("effort")))
        }

        try self.init(name: name, links: links, joints: joints)
    }

    private static func pose(_ origin: XMLElement?, context: String) throws -> Pose3 {
        guard let origin else { return .identity }
        return Pose3(
            xyz: try vector(origin.attribute(forName: "xyz")?.stringValue,
                            default: .zero, context: context + " xyz"),
            rpy: try vector(origin.attribute(forName: "rpy")?.stringValue,
                            default: .zero, context: context + " rpy"))
    }

    private static func vector(_ text: String?, default fallback: SIMD3<Double>,
                               context: String) throws -> SIMD3<Double> {
        guard let text else { return fallback }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        guard parts.count == 3,
              let x = Double(parts[0]), let y = Double(parts[1]), let z = Double(parts[2]),
              x.isFinite, y.isFinite, z.isFinite else {
            throw Error.malformed("\(context): expected 3 numbers, got '\(text)'")
        }
        return SIMD3(x, y, z)
    }
}

// MARK: - JointID ↔ URDF joint name

extension JointID {
    /// ROBOTIS OP2 URDF 의 관절 이름.
    public var urdfJointName: String {
        switch self {
        case .rShoulderPitch: return "r_sho_pitch"
        case .lShoulderPitch: return "l_sho_pitch"
        case .rShoulderRoll:  return "r_sho_roll"
        case .lShoulderRoll:  return "l_sho_roll"
        case .rElbow:         return "r_el"
        case .lElbow:         return "l_el"
        case .rHipYaw:        return "r_hip_yaw"
        case .lHipYaw:        return "l_hip_yaw"
        case .rHipRoll:       return "r_hip_roll"
        case .lHipRoll:       return "l_hip_roll"
        case .rHipPitch:      return "r_hip_pitch"
        case .lHipPitch:      return "l_hip_pitch"
        case .rKnee:          return "r_knee"
        case .lKnee:          return "l_knee"
        case .rAnklePitch:    return "r_ank_pitch"
        case .lAnklePitch:    return "l_ank_pitch"
        case .rAnkleRoll:     return "r_ank_roll"
        case .lAnkleRoll:     return "l_ank_roll"
        case .headPan:        return "head_pan"
        case .headTilt:       return "head_tilt"
        }
    }

    public init?(urdfJointName name: String) {
        guard let match = JointID.allCases.first(where: { $0.urdfJointName == name }) else {
            return nil
        }
        self = match
    }
}

extension RobotPose {
    /// URDF 관절 이름 → 각도(rad). `RobotModel.linkTransforms(angles:)` 입력.
    public var urdfJointAngles: [String: Double] {
        var out: [String: Double] = [:]
        out.reserveCapacity(JointID.allCases.count)
        for j in JointID.allCases { out[j.urdfJointName] = radians(j) }
        return out
    }
}
