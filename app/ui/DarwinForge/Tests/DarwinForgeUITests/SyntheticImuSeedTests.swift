import XCTest
import ForgeCore
@testable import DarwinForgeUI

/// 합성 IMU 의 시드 재현성.
///
/// 회귀 비교·벤치가 "어제와 같은 신호" 를 다시 만들 수 있으려면 같은 시드에서
/// 출력이 바이트 단위로 같아야 한다. 화면 미리보기와 같은 경로
/// (`WalkEngine.tick` → `SyntheticImuGenerator.sample`) 로 400 sample 을 만든다.
final class SyntheticImuSeedTests: XCTestCase {

    /// 미리보기와 같은 파이프라인을 `seed` 로 한 번 돌려 전 sample 의 비트열을 이어 붙인다.
    private func run(seed: UInt64, samples: Int = 400,
                     gyroSigma: Double = 0.02, accelSigma: Double = 0.05) -> Data {
        let generator = SyntheticImuGenerator(gyroNoiseSigma: gyroSigma, accelNoiseSigma: accelSigma)
        let engine = WalkEngine()
        engine.setCommand(x: 0.02, y: 0.0, a: 0.05, enabled: true)
        var rng = SplitMix64(seed: seed)
        var prev: FootTargets?
        var out = Data(capacity: samples * 6 * 8)
        for _ in 0..<samples {
            let foot = engine.tick(dtMs: 10)
            let imu = generator.sample(
                prev: prev, curr: foot, dtSeconds: 0.01,
                command: .init(x: 0.02, y: 0.0, a: 0.05), using: &rng)
            prev = foot
            for value in [imu.gyro.x, imu.gyro.y, imu.gyro.z, imu.accel.x, imu.accel.y, imu.accel.z] {
                withUnsafeBytes(of: value.bitPattern.littleEndian) { out.append(contentsOf: $0) }
            }
        }
        return out
    }

    func testSameSeed_두_번_실행이_바이트단위로_같다() {
        let first = run(seed: 20_261_223)
        let second = run(seed: 20_261_223)
        XCTAssertEqual(first.count, 400 * 6 * 8)
        XCTAssertEqual(first, second)
    }

    func testDifferentSeed_출력이_다르다() {
        XCTAssertNotEqual(run(seed: 1), run(seed: 2))
    }

    func testSeededRun_노이즈가_실제로_실린다() {
        // 시드 경로가 노이즈를 건너뛰어 "같다" 가 되는 가짜 통과를 막는다.
        let noisy = run(seed: 7)
        let clean = run(seed: 7, gyroSigma: 0, accelSigma: 0)
        XCTAssertNotEqual(noisy, clean)
    }

    func testZeroSigma_난수를_소비하지_않는다() {
        // sigma 0 이면 생성기를 건드리지 않아야 한다 — 노이즈 없는 채널이 다른 채널의
        // 난수 순서를 밀면 sigma 설정에 따라 재현 수열이 달라진다.
        let generator = SyntheticImuGenerator(gyroNoiseSigma: 0, accelNoiseSigma: 0)
        let engine = WalkEngine()
        engine.setCommand(x: 0, y: 0, a: 0, enabled: false)
        let foot = engine.tick(dtMs: 0)
        var rng = SplitMix64(seed: 99)
        _ = generator.sample(prev: foot, curr: foot, dtSeconds: 0.01, command: .zero, using: &rng)
        var untouched = SplitMix64(seed: 99)
        XCTAssertEqual(rng.next(), untouched.next())
    }

    func testSeededNoise_표준편차가_sigma_근처() {
        // 시드 고정이라 결정론적 — Box-Muller 배선(스케일·분포)이 깨지면 잡힌다.
        var rng = SplitMix64(seed: 2026)
        let sigma = 0.05
        let n = 20_000
        var sum = 0.0, sumSq = 0.0
        for _ in 0..<n {
            let v = SyntheticImuGenerator.gaussianNoise(sigma: sigma, using: &rng)
            sum += v; sumSq += v * v
        }
        let mean = sum / Double(n)
        let std = (sumSq / Double(n) - mean * mean).squareRoot()
        XCTAssertEqual(mean, 0, accuracy: 0.002)
        XCTAssertEqual(std, sigma, accuracy: 0.002)
    }

    func testUnitUniform_범위는_0이상_1미만() {
        var maxBits = ConstantGenerator(value: .max)
        var zeroBits = ConstantGenerator(value: 0)
        let top = SyntheticImuGenerator.unitUniform(using: &maxBits)
        XCTAssertLessThan(top, 1.0)
        XCTAssertGreaterThan(top, 0.999_999)
        XCTAssertEqual(SyntheticImuGenerator.unitUniform(using: &zeroBits), 0.0)
    }

    func testDefaultSample_시스템난수_경로는_그대로_노이즈를_낸다() {
        // 기존 호출부(WalkDiagnosticsView)가 쓰는 시드 없는 경로 — 여전히 매번 다른 노이즈.
        let generator = SyntheticImuGenerator()
        let engine = WalkEngine()
        engine.setCommand(x: 0, y: 0, a: 0, enabled: false)
        let foot = engine.tick(dtMs: 0)
        let a = generator.sample(prev: foot, curr: foot, dtSeconds: 0.01, command: .zero)
        let b = generator.sample(prev: foot, curr: foot, dtSeconds: 0.01, command: .zero)
        XCTAssertNotEqual(a, b, "시스템 난수 두 번이 6 채널 모두 같을 확률은 사실상 0")
        // 노이즈는 sigma 규모 — 정지 상태 accel.z 는 g 근처 (0.05 σ 의 20σ 이내).
        XCTAssertEqual(a.accel.z, 9.81, accuracy: 1.0)
    }
}

/// 항상 같은 값을 내는 생성기 — 균등 변환의 양 끝을 확인하는 용도.
private struct ConstantGenerator: RandomNumberGenerator {
    let value: UInt64
    mutating func next() -> UInt64 { value }
}
