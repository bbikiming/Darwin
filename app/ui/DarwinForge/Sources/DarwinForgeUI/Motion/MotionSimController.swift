import ForgeCore
import SwiftUI

/// 앱 번들에 든 시뮬레이션 자료의 위치.
public struct MotionSimAssets: Equatable, Sendable {
    /// MuJoCo 장면 파일.
    public let model: URL
    /// 공식 동작 파일(motion_4096.bin).
    public let motions: URL

    public init(model: URL, motions: URL) {
        self.model = model
        self.motions = motions
    }

    /// 번들의 `Simulation` 폴더에서 찾는다. 모델은 옆의 `Meshes` 폴더를 상대 경로로 읽는다.
    public static func bundled() -> MotionSimAssets? {
        guard let model = SafeResourceBundle.url(forResource: "scene", withExtension: "xml",
                                                 subdirectory: "Simulation"),
              let motions = SafeResourceBundle.url(forResource: "motion_4096", withExtension: "bin",
                                                   subdirectory: "Simulation")
        else { return nil }
        return MotionSimAssets(model: model, motions: motions)
    }
}

/// 시뮬 검사 결과 시트에 넘기는 값.
public struct MotionSimSheet: Identifiable, Equatable {
    public enum Outcome: Equatable {
        /// 시뮬이 돌았다(넘어졌더라도).
        case report(MotionSimReport)
        /// 시뮬이 돌지 못했다. 사용자에게 보여 줄 문장.
        case failure(String)
    }

    public let id = UUID()
    /// 검사한 공식 쪽 번호.
    public let page: Int
    public let outcome: Outcome

    public static func == (lhs: MotionSimSheet, rhs: MotionSimSheet) -> Bool { lhs.id == rhs.id }
}

/// "시뮬에서 확인" 버튼의 상태와 실행. 계산은 주 스레드 밖에서 돈다. 로봇에는 아무것도 보내지 않는다.
@MainActor
public final class MotionSimController: ObservableObject {
    /// 쪽 하나를 돌리는 함수. 시험에서는 가짜를 넣는다.
    public typealias Runner = @Sendable (_ page: Int, _ assets: MotionSimAssets) throws -> MotionSimReport

    /// 지금 계산 중인 쪽. 없으면 nil.
    @Published public private(set) var runningPage: Int?
    /// 띄울 결과 시트.
    @Published public var sheet: MotionSimSheet?

    private let available: Bool
    private let assets: () -> MotionSimAssets?
    private let runner: Runner
    private var task: Task<Void, Never>?

    public init(available: Bool = MotionSim.isAvailable,
                assets: @escaping () -> MotionSimAssets? = MotionSimAssets.bundled,
                runner: @escaping Runner = { page, assets in
                    try MotionSim.checkOfficialPage(page, model: assets.model, motions: assets.motions)
                }) {
        self.available = available
        self.assets = assets
        self.runner = runner
    }

    deinit { task?.cancel() }

    /// 이 빌드에서 버튼을 보일지. 인텔 맥에는 물리 엔진이 없으므로 숨긴다.
    public var isAvailable: Bool { available }

    /// 공식 쪽 하나를 검사한다. 이미 돌고 있으면 무시한다.
    public func check(officialPage page: Int) {
        guard runningPage == nil else { return }
        guard available else {
            sheet = MotionSimSheet(page: page, outcome: .failure(Self.describe(MotionSimError.unavailable)))
            return
        }
        guard let assets = assets() else {
            sheet = MotionSimSheet(page: page, outcome: .failure(
                "앱에 시뮬레이션 자료(모델·공식 동작 파일)가 들어 있지 않아요. scripts/build-mac.sh 로 다시 빌드해 주세요."))
            return
        }
        runningPage = page
        let runner = self.runner
        task = Task { [weak self] in
            let outcome: MotionSimSheet.Outcome = await Task.detached(priority: .userInitiated) {
                do {
                    return .report(try runner(page, assets))
                } catch {
                    return .failure(MotionSimController.describe(error))
                }
            }.value
            guard let self, !Task.isCancelled else { return }
            self.runningPage = nil
            self.sheet = MotionSimSheet(page: page, outcome: outcome)
        }
    }

    /// 화면을 떠날 때 부른다. 돌던 계산의 결과는 버린다(계산 자체는 끝까지 돈다 — 길어야 수 초).
    public func cancel() {
        task?.cancel()
        task = nil
        runningPage = nil
    }

    nonisolated static func describe(_ error: Error) -> String {
        switch error as? MotionSimError {
        case .unavailable?:
            return "이 Mac 에서는 물리 시뮬레이션을 쓸 수 없어요 (Apple Silicon 전용 기능)."
        case .failed(let why)?:
            return "시뮬레이션을 돌리지 못했어요: \(why)"
        case .encodeFailed(let why)?, .decodeFailed(let why)?:
            return "시뮬레이션 결과를 주고받다가 문제가 생겼어요: \(why)"
        case nil:
            return "시뮬레이션을 돌리지 못했어요: \(error.localizedDescription)"
        }
    }
}
