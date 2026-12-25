import AppKit
import SceneKit
import SwiftUI

/// SwiftUI 측에서 `InteractiveSceneView`의 카메라를 조작하는 브리지.
///
/// 사용 패턴:
/// ```swift
/// @StateObject var camera = CameraController()
/// RobotScene3D(controller: camera, ...)
/// Button("앞") { camera.goToFace(.front) }
/// ```
@MainActor
public final class CameraController: ObservableObject {
    /// `RobotScene3D.makeNSView`가 생성한 view를 여기에 등록.
    public weak var view: InteractiveSceneView? {
        didSet { syncToView() }   // 새 view 등록 시 토글 상태 재주입(SwiftUID 라이프사이클 안전).
    }

    /// **W4 (2026-06-12)** — 턴테이블 자동 회전 토글. 기본 off (idle CPU 계약 보존).
    @Published public var turntableEnabled = false {
        didSet { view?.turntableRadPerSec = turntableEnabled ? Self.turntableRate : 0 }
    }

    /// **W4 (2026-06-12)** — DOF 시네마틱 토글. Studio/Motion 옵트인, 기본 off.
    @Published public var cinematicEnabled = false {
        didSet { view?.depthOfFieldEnabled = cinematicEnabled }
    }

    /// 직교 투영 토글 — 원근 없이 본다. 기본 off.
    @Published public var orthographicEnabled = false {
        didSet { view?.orthographic = orthographicEnabled }
    }

    /// 턴테이블 회전 속도 (rad/s). ~0.45 rad/s ≈ 26°/s → 한 바퀴 ≈ 14초.
    private static let turntableRate: CGFloat = 0.45

    public init() {}

    public func goToFace(_ face: CameraFace) {
        view?.goToFace(face)
    }

    public func reset() {
        view?.resetCamera()
    }

    /// 선택된 관절(없으면 로봇 전체)에 초점을 맞춘다. 뷰포트에서 F 키와 같다.
    public func focus() {
        view?.focusOnSelection()
    }

    /// view 가 (재)등록될 때 현재 토글 상태를 새 view 에 반영.
    private func syncToView() {
        view?.turntableRadPerSec = turntableEnabled ? Self.turntableRate : 0
        view?.depthOfFieldEnabled = cinematicEnabled
        view?.orthographic = orthographicEnabled
    }
}
