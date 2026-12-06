import Foundation
import ForgeCore

/// 앱에 번들된 로봇 기구 모델 + 형상 분석 결과.
///
/// URDF(`Resources/URDF/*.xacro`)와 STL(`Resources/Meshes/*.stl`)을 한 번 읽어
/// 리그 구성 · 무게중심 · 자기충돌 검사가 공유한다. 로드에 실패하면 `nil` — 호출자는
/// 종전의 하드코딩 경로로 폴백한다(뷰어가 비지 않게).
enum BundledRobotModel {

    struct Loaded: Sendable {
        let model: RobotModel
        /// 링크 이름 → 형상 요약(링크 frame). mesh 를 읽지 못한 링크는 빠진다.
        let shapes: [String: LinkShape]
        let collision: SelfCollisionChecker
    }

    /// ROBOTIS OP2. 최초 접근 시 1회 로드(약 5 MB STL 분석).
    static let op2: Loaded? = load(
        xacro: SafeResourceBundle.url(forResource: "robotis_op2.urdf",
                                      withExtension: "xacro",
                                      subdirectory: "URDF"),
        meshURL: { name in
            SafeResourceBundle.url(forResource: name, withExtension: "stl", subdirectory: "Meshes")
        })

    /// 임의 위치에서 로드 — 테스트가 vendor 원본을 직접 읽을 때 쓴다.
    static func load(xacro: URL?, meshURL: (String) -> URL?) -> Loaded? {
        guard let xacro else {
            DFLog.visualization.warning("robot model: URDF resource not found — using built-in rig")
            return nil
        }
        do {
            let model = try RobotModel.load(xacro: xacro)
            var shapes: [String: LinkShape] = [:]
            for link in model.links.values {
                guard let visual = link.visual,
                      let url = meshURL(visual.meshName),
                      let data = try? Data(contentsOf: url),
                      let triangles = try? MeshAnalysis.readBinarySTL(data) else { continue }
                shapes[link.name] = MeshAnalysis.shape(meshTriangles: triangles, visual: visual)
            }
            // 중립·보행 준비 자세에서 맞닿는 쌍은 설계상 접촉 — 경보에서 제외.
            let collision = SelfCollisionChecker(
                model: model, shapes: shapes,
                referenceAngles: [RobotPose.center.urdfJointAngles,
                                  RobotPose.walkReady.urdfJointAngles])
            return Loaded(model: model, shapes: shapes, collision: collision)
        } catch {
            DFLog.visualization.warning(
                "robot model: URDF load failed (\(String(describing: error), privacy: .public)) — using built-in rig")
            return nil
        }
    }
}
