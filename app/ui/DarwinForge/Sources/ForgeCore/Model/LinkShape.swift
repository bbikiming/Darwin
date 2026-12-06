import Foundation
import simd

/// 방향이 있는 직육면체(OBB) — 링크 형상의 충돌용 근사.
///
/// DARwIn-OP 의 링크는 서보(직육면체)와 판금 브래킷으로 이루어져 캡슐보다 상자가
/// 훨씬 타이트하게 맞는다. 캡슐로 감싸면 몸통·발처럼 넓적한 부품이 크게 부풀어
/// 평범한 자세에서도 "충돌" 오경보가 난다.
public struct OrientedBox: Sendable, Equatable {
    public var center: SIMD3<Double>
    /// 열(column)이 상자의 세 축(단위 벡터, 서로 직교).
    public var axes: simd_double3x3
    public var halfExtents: SIMD3<Double>

    public init(center: SIMD3<Double>, axes: simd_double3x3, halfExtents: SIMD3<Double>) {
        self.center = center
        self.axes = axes
        self.halfExtents = halfExtents
    }

    public var volume: Double { 8 * halfExtents.x * halfExtents.y * halfExtents.z }

    /// 강체 변환 적용 (스케일 없는 4x4).
    public func transformed(by m: simd_double4x4) -> OrientedBox {
        let r = simd_double3x3(
            SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
            SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
            SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        let c = m * SIMD4(center.x, center.y, center.z, 1)
        return OrientedBox(center: SIMD3(c.x, c.y, c.z), axes: r * axes, halfExtents: halfExtents)
    }

    /// 두 상자의 겹침 깊이 (m) — 분리축 정리(SAT, 15축).
    ///
    /// - Returns: 양수면 겹침(모든 축에서 겹치는 양의 최솟값 = 빼내는 데 필요한 최소
    ///   이동량). 0 이하면 분리 — 값은 가장 크게 벌어진 축에서의 간격(음수).
    public static func overlapDepth(_ a: OrientedBox, _ b: OrientedBox) -> Double {
        let d = b.center - a.center
        var minOverlap = Double.infinity

        func test(_ axis: SIMD3<Double>) -> Bool {
            let len = simd_length(axis)
            // 두 모서리가 거의 평행하면 외적이 0 — 그 축은 면 축이 이미 덮는다.
            guard len > 1e-9 else { return true }
            let n = axis / len
            let ra = a.halfExtents.x * abs(simd_dot(a.axes.columns.0, n))
                   + a.halfExtents.y * abs(simd_dot(a.axes.columns.1, n))
                   + a.halfExtents.z * abs(simd_dot(a.axes.columns.2, n))
            let rb = b.halfExtents.x * abs(simd_dot(b.axes.columns.0, n))
                   + b.halfExtents.y * abs(simd_dot(b.axes.columns.1, n))
                   + b.halfExtents.z * abs(simd_dot(b.axes.columns.2, n))
            let overlap = ra + rb - abs(simd_dot(d, n))
            if overlap < minOverlap { minOverlap = overlap }
            return overlap > 0
        }

        let aAxes = [a.axes.columns.0, a.axes.columns.1, a.axes.columns.2]
        let bAxes = [b.axes.columns.0, b.axes.columns.1, b.axes.columns.2]
        var separated = false
        for ax in aAxes where !test(ax) { separated = true }
        for bx in bAxes where !test(bx) { separated = true }
        for ax in aAxes {
            for bx in bAxes where !test(simd_cross(ax, bx)) { separated = true }
        }
        // 분리된 경우 minOverlap 은 음수(가장 큰 간격의 부호 반전)로 남는다.
        _ = separated
        return minOverlap
    }
}

/// 링크 하나의 형상 요약 — 링크 frame 기준.
public struct LinkShape: Sendable, Equatable {
    /// 질량 중심 근사 (균일 밀도 가정의 mesh 부피 중심).
    public var centroid: SIMD3<Double>
    /// 충돌용 경계 상자.
    public var box: OrientedBox
    /// mesh 가 닫힌 곡면으로 판정돼 부피 중심을 썼는가 (아니면 상자 중심 폴백).
    public var centroidFromVolume: Bool
}

/// STL mesh 분석 — 부피 중심과 경계 상자.
public enum MeshAnalysis {

    public enum Error: Swift.Error, Equatable {
        case truncated
        case empty
    }

    /// binary STL → 삼각형 정점 나열 (3개씩 한 면). 단위 변환 없음.
    public static func readBinarySTL(_ data: Data) throws -> [SIMD3<Double>] {
        guard data.count >= 84 else { throw Error.truncated }
        let triCount: Int = data.withUnsafeBytes { ptr in
            Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 80, as: UInt32.self)))
        }
        guard triCount > 0 else { throw Error.empty }
        // 파일 길이로 검증한 뒤에만 할당 — 헤더의 면 개수를 그대로 믿지 않는다.
        guard triCount <= (data.count - 84) / 50 else { throw Error.truncated }
        var out: [SIMD3<Double>] = []
        out.reserveCapacity(triCount * 3)
        data.withUnsafeBytes { ptr in
            var offset = 84
            for _ in 0..<triCount {
                offset += 12   // face normal
                for _ in 0..<3 {
                    func f(_ o: Int) -> Double {
                        Double(Float(bitPattern: UInt32(
                            littleEndian: ptr.loadUnaligned(fromByteOffset: o, as: UInt32.self))))
                    }
                    out.append(SIMD3(f(offset), f(offset + 4), f(offset + 8)))
                    offset += 12
                }
                offset += 2    // attribute byte count
            }
        }
        return out
    }

    /// 부호 있는 사면체 합으로 구한 부피와 부피 중심. 삼각형 나열(3개씩) 입력.
    public static func volumeCentroid(triangles: [SIMD3<Double>])
        -> (volume: Double, centroid: SIMD3<Double>) {
        var volume = 0.0
        var weighted = SIMD3<Double>.zero
        // 원점이 mesh 에서 멀면 수치 오차가 커지므로 첫 정점을 기준으로 삼는다.
        let ref = triangles.first ?? .zero
        var i = 0
        while i + 2 < triangles.count {
            let a = triangles[i] - ref, b = triangles[i + 1] - ref, c = triangles[i + 2] - ref
            let v = simd_dot(a, simd_cross(b, c)) / 6
            volume += v
            weighted += v * (a + b + c) / 4
            i += 3
        }
        guard abs(volume) > 0 else { return (0, ref) }
        return (abs(volume), ref + weighted / volume)
    }

    /// 주어진 축(열 = 단위 직교 벡터)에 정렬된 최소 경계 상자.
    public static func boundingBox(points: [SIMD3<Double>], axes: simd_double3x3) -> OrientedBox {
        var lo = SIMD3<Double>(repeating: .infinity)
        var hi = SIMD3<Double>(repeating: -.infinity)
        let inv = axes.transpose
        for p in points {
            let q = inv * p
            lo = simd_min(lo, q)
            hi = simd_max(hi, q)
        }
        guard lo.x.isFinite else {
            return OrientedBox(center: .zero, axes: axes, halfExtents: .zero)
        }
        return OrientedBox(center: axes * ((lo + hi) / 2), axes: axes, halfExtents: (hi - lo) / 2)
    }

    /// 점 분포의 주축 (공분산 고유벡터, Jacobi 회전). 열이 단위 직교 벡터.
    public static func principalAxes(points: [SIMD3<Double>]) -> simd_double3x3 {
        guard points.count >= 3 else { return matrix_identity_double3x3 }
        var mean = SIMD3<Double>.zero
        for p in points { mean += p }
        mean /= Double(points.count)
        var c = simd_double3x3(0)
        for p in points {
            let d = p - mean
            c += simd_double3x3(d * d.x, d * d.y, d * d.z)
        }
        var a = c
        var v = matrix_identity_double3x3
        for _ in 0..<24 {
            // 가장 큰 비대각 원소를 0 으로 만드는 회전.
            var p = 0, q = 1
            var best = abs(a[1][0])
            if abs(a[2][0]) > best { best = abs(a[2][0]); p = 0; q = 2 }
            if abs(a[2][1]) > best { best = abs(a[2][1]); p = 1; q = 2 }
            let scale = abs(a[0][0]) + abs(a[1][1]) + abs(a[2][2])
            guard best > 1e-14 * max(scale, 1e-300) else { break }
            let theta = 0.5 * atan2(2 * a[q][p], a[q][q] - a[p][p])
            let cs = cos(theta), sn = sin(theta)
            var j = matrix_identity_double3x3
            j[p][p] = cs; j[q][q] = cs
            j[q][p] = sn; j[p][q] = -sn     // column q, row p = sn
            a = j.transpose * a * j
            v = v * j
        }
        // 오른손 좌표계 유지 + 정규화.
        var x = simd_normalize(v.columns.0)
        var y = v.columns.1 - simd_dot(v.columns.1, x) * x
        guard simd_length(y) > 1e-12 else { return matrix_identity_double3x3 }
        y = simd_normalize(y)
        let z = simd_cross(x, y)
        x = simd_cross(y, z)
        return simd_double3x3(x, y, z)
    }

    /// mesh(자체 frame, 원 단위) + URDF visual → 링크 frame 의 형상 요약.
    ///
    /// 경계 상자는 **링크 축 정렬 상자**와 **주축 정렬 상자** 중 부피가 작은 쪽을 고른다.
    /// 서보 기반 링크는 대개 링크 frame 에 맞춰 설계돼 전자가 이기지만, 비스듬히 달린
    /// 부품은 후자가 더 타이트하다.
    public static func shape(meshTriangles: [SIMD3<Double>],
                             visual: RobotModel.Visual) -> LinkShape {
        let m = visual.origin.matrix
        let pts: [SIMD3<Double>] = meshTriangles.map { p in
            let s = p * visual.scale
            let q = m * SIMD4(s.x, s.y, s.z, 1)
            return SIMD3(q.x, q.y, q.z)
        }
        let aligned = boundingBox(points: pts, axes: matrix_identity_double3x3)
        let principal = boundingBox(points: pts, axes: principalAxes(points: pts))
        let box = principal.volume < aligned.volume * 0.98 ? principal : aligned

        let (volume, centroid) = volumeCentroid(triangles: pts)
        // 닫힌 곡면이 아니면 사면체 합이 엉뚱한 곳을 가리킨다 — 상자 밖이거나 부피가
        // 상자에 비해 터무니없으면 버리고 상자 중심을 쓴다.
        let local = aligned.axes.transpose * (centroid - aligned.center)
        let slack = aligned.halfExtents + SIMD3(repeating: 1e-6)
        let inside = abs(local.x) <= slack.x && abs(local.y) <= slack.y && abs(local.z) <= slack.z
        let plausible = volume > 1e-12 && volume <= aligned.volume * 1.001
        if inside && plausible {
            return LinkShape(centroid: centroid, box: box, centroidFromVolume: true)
        }
        return LinkShape(centroid: aligned.center, box: box, centroidFromVolume: false)
    }
}
