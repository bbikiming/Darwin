import ForgeCore
import Foundation

/// 3D 장면에 자세를 SwiftUI 를 거치지 않고 바로 넣는 통로.
///
/// 재생처럼 초당 수십 번 자세가 바뀌는 화면이 `RobotScene3D(pose:)` 를 매번 새로 만들면, 그때마다
/// SwiftUI 가 창 전체의 배치를 다시 계산한다(2026-12-25 측정: 재생 중 메인 스레드의 대부분).
/// 이 통로로 넣으면 장면의 노드만 바뀌고 SwiftUI 는 깨어나지 않는다.
@MainActor
public final class RobotSceneLiveSource {
    public init() {}

    /// `RobotScene3D` 가 자기 장면에 연결한다. 연결 전에는 `show` 가 아무 일도 하지 않는다.
    var sink: ((RobotPose, RobotBasePose?) -> Void)?

    public func show(pose: RobotPose, basePose: RobotBasePose?) {
        sink?(pose, basePose)
    }
}
