import SceneKit
import XCTest
@testable import DarwinForgeUI

/// 메시는 한 번만 파싱하고, 화면마다 서로 독립인 복사본을 받는다.
final class STLGeometryCacheTests: XCTestCase {
    private var url: URL!

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stl-cache-\(UUID().uuidString).stl")
        try Self.triangle(z: 0).write(to: url)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
    }

    /// 삼각형 하나짜리 바이너리 STL.
    private static func triangle(z: Float, count: Int = 1) -> Data {
        var data = Data(count: 80)
        withUnsafeBytes(of: UInt32(count).littleEndian) { data.append(contentsOf: $0) }
        for _ in 0..<count {
            let floats: [Float] = [0, 0, 1, 0, 0, z, 1, 0, z, 0, 1, z]
            for value in floats { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
            data.append(contentsOf: [0, 0])
        }
        return data
    }

    func testSecondLoadSharesVerticesButNotMaterials() throws {
        let first = try STLLoader.loadGeometry(url: url)
        let before = STLLoader.cachedGeometryCount
        let second = try STLLoader.loadGeometry(url: url)
        XCTAssertEqual(STLLoader.cachedGeometryCount, before, "다시 파싱하지 않는다")
        XCTAssertFalse(first === second, "화면마다 다른 객체")
        XCTAssertEqual(first.sources(for: .vertex).first?.data, second.sources(for: .vertex).first?.data)

        // 한쪽에 머티리얼을 넣어도 다른 쪽과 캐시의 원본은 그대로다(강조 표시가 다른 화면으로 새지 않는다).
        let red = SCNMaterial()
        first.firstMaterial = red
        XCTAssertFalse(second.firstMaterial === red)
        XCTAssertFalse(try STLLoader.loadGeometry(url: url).firstMaterial === red)
    }

    func testScaleAndEditedFilesGetTheirOwnEntries() throws {
        let small = try STLLoader.loadGeometry(url: url, scale: 1).boundingBox
        let big = try STLLoader.loadGeometry(url: url, scale: 2).boundingBox
        XCTAssertEqual(Float(big.max.x), Float(small.max.x) * 2, accuracy: 1e-5)

        // 파일이 바뀌면(크기가 달라진다) 옛 메시를 주지 않는다.
        try Self.triangle(z: 3, count: 2).write(to: url)
        let edited = try STLLoader.loadGeometry(url: url, scale: 1)
        XCTAssertEqual(Float(edited.boundingBox.max.z), 3, accuracy: 1e-5)
    }

    func testMissingMeshStillThrows() {
        XCTAssertThrowsError(try STLLoader.loadGeometry(named: "없는-메시"))
        XCTAssertThrowsError(try STLLoader.loadGeometry(url: url.appendingPathExtension("none")))
    }
}
