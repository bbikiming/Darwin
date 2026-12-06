import Foundation
import simd

/// 링크 형상(경계 상자) 기반 자기충돌 검사.
///
/// 종전 검사는 "무릎 각도 부호" 같은 규칙 4개뿐이라 팔이 몸통을 파고드는 자세를
/// 잡지 못했다. 이 검사는 순기구학으로 각 링크 상자를 실제 위치에 놓고 서로
/// 겹치는지를 본다.
///
/// # 오경보 억제 (allowed collision matrix)
/// 경계 상자는 실제 형상보다 크므로 그대로 쓰면 항상 겹치는 쌍이 생긴다. 생성 시
/// 다음 쌍을 영구 제외한다 (MoveIt 의 ACM 과 같은 방식):
/// - 관절로 직접 이어진 부모-자식 링크.
/// - 기준 자세(들)에서 이미 겹치는 쌍 — 설계상 맞닿아 있는 부품.
public struct SelfCollisionChecker: Sendable {

    public struct Collision: Sendable, Equatable {
        public let linkA: String
        public let linkB: String
        /// 겹침 깊이 (m).
        public let depth: Double
    }

    public let model: RobotModel
    public let shapes: [String: LinkShape]
    /// 이 깊이(m) 이하의 겹침은 무시.
    ///
    /// 경계 상자는 실제 형상보다 크다 — 팔을 몸 옆에 곧게 내린 자세에서 아래팔 상자와
    /// 허벅지 상자가 5 mm 겹치지만 실물은 닿지 않는다. 기본 8 mm 는 그런 스침을
    /// 걸러내고, 실제로 파고드는 자세(수 cm)만 남긴다. 즉 이 검사는 "닿기 직전"이
    /// 아니라 **"확실히 겹침"** 을 알린다.
    public let margin: Double
    /// 검사에서 제외된 쌍 수 (진단용).
    public var ignoredPairCount: Int { ignored.count }

    private let pairs: [(String, String)]
    private let ignored: Set<String>

    /// - Parameters:
    ///   - referenceAngles: 이 자세들에서 이미 겹치는 쌍은 설계상 접촉으로 보고 제외.
    ///     기본값은 중립 자세 하나.
    public init(model: RobotModel,
                shapes: [String: LinkShape],
                margin: Double = 0.008,
                referenceAngles: [[String: Double]] = [[:]]) {
        self.model = model
        self.shapes = shapes
        self.margin = margin

        let names = shapes.keys.sorted()
        var ignored: Set<String> = []
        var candidates: [(String, String)] = []
        for i in 0..<names.count {
            for j in (i + 1)..<names.count {
                let a = names[i], b = names[j]
                if model.areAdjacent(a, b) {
                    ignored.insert(Self.key(a, b))
                } else {
                    candidates.append((a, b))
                }
            }
        }
        for angles in referenceAngles {
            let boxes = Self.worldBoxes(model: model, shapes: shapes, angles: angles)
            for (a, b) in candidates {
                guard let ba = boxes[a], let bb = boxes[b] else { continue }
                if OrientedBox.overlapDepth(ba, bb) > margin { ignored.insert(Self.key(a, b)) }
            }
        }
        self.ignored = ignored
        self.pairs = candidates.filter { !ignored.contains(Self.key($0.0, $0.1)) }
    }

    /// 주어진 관절 각도에서 겹치는 링크 쌍 (깊은 순).
    public func collisions(angles: [String: Double]) -> [Collision] {
        let boxes = Self.worldBoxes(model: model, shapes: shapes, angles: angles)
        var out: [Collision] = []
        for (a, b) in pairs {
            guard let ba = boxes[a], let bb = boxes[b] else { continue }
            let depth = OrientedBox.overlapDepth(ba, bb)
            if depth > margin { out.append(Collision(linkA: a, linkB: b, depth: depth)) }
        }
        return out.sorted { $0.depth > $1.depth }
    }

    /// 충돌에 관여한 링크 이름 집합.
    public func collidingLinks(angles: [String: Double]) -> Set<String> {
        var out: Set<String> = []
        for c in collisions(angles: angles) { out.insert(c.linkA); out.insert(c.linkB) }
        return out
    }

    public func isIgnored(_ a: String, _ b: String) -> Bool { ignored.contains(Self.key(a, b)) }

    private static func key(_ a: String, _ b: String) -> String {
        a < b ? "\(a)|\(b)" : "\(b)|\(a)"
    }

    private static func worldBoxes(model: RobotModel,
                                   shapes: [String: LinkShape],
                                   angles: [String: Double]) -> [String: OrientedBox] {
        let transforms = model.linkTransforms(angles: angles)
        var out: [String: OrientedBox] = [:]
        out.reserveCapacity(shapes.count)
        for (name, shape) in shapes {
            guard let t = transforms[name] else { continue }
            out[name] = shape.box.transformed(by: t)
        }
        return out
    }
}

extension RobotModel {
    /// 질량 중심 (루트 링크 frame, m).
    ///
    /// 링크별 질량은 URDF, 링크 안에서의 질량 중심은 `shapes` 의 부피 중심을 쓴다
    /// (형상이 없는 링크는 URDF inertial origin). 질량이 0 인 모델이면 nil.
    public func centerOfMass(angles: [String: Double] = [:],
                             shapes: [String: LinkShape] = [:]) -> SIMD3<Double>? {
        let transforms = linkTransforms(angles: angles)
        var sum = SIMD3<Double>.zero
        var total = 0.0
        for (name, link) in links where link.mass > 0 {
            guard let t = transforms[name] else { continue }
            let local = shapes[name]?.centroid ?? link.inertialOrigin.xyz
            let world = t * SIMD4(local.x, local.y, local.z, 1)
            sum += link.mass * SIMD3(world.x, world.y, world.z)
            total += link.mass
        }
        return total > 0 ? sum / total : nil
    }
}
