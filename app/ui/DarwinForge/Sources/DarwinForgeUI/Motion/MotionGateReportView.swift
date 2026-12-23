import ForgeCore
import SwiftUI

/// 송신이 거부됐을 때 사용자에게 보여 주는 안전 검사 결과.
///
/// "왜 로봇이 안 움직였는가" 에 대한 답이다. 종전에는 검사 자체가 없었고, 검증을
/// 하려면 터미널에서 cargo 를 돌려야 했다. 여기 나오는 소견은 CLI·MCP 가 내는 것과
/// 같은 Rust 게이트의 결과다.
struct MotionSendRefusal: Identifiable, Equatable {
    let id = UUID()
    /// 한 줄 요약.
    let summary: String
    /// 게이트 리포트 (게이트까지 가지 못한 거부면 nil).
    let report: MotionGateReport?

    static func == (lhs: MotionSendRefusal, rhs: MotionSendRefusal) -> Bool { lhs.id == rhs.id }
}

struct MotionGateReportView: View {
    let refusal: MotionSendRefusal
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.md) {
            HStack(spacing: DFSpace.sm) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(DFColor.danger)
                Text("로봇으로 보내지 않았어요")
                    .font(DFFont.bodyEmph)
                Spacer()
                Text(MotionExecutor.targetLabel)
                    .font(.system(size: DFFontSize.s10, weight: .semibold))
                    .foregroundStyle(DFColor.textSecondary)
                    .padding(.horizontal, DFSpace.sm)
                    .padding(.vertical, DFSpace.xs2)
                    .background(DFColor.elev2)
                    .clipShape(Capsule())
                    .help("이 동작은 Mac 이 프레임마다 목표를 보내는 방식으로 실행됩니다.")
            }

            Text(refusal.summary)
                .font(.system(size: DFFontSize.s12))
                .fixedSize(horizontal: false, vertical: true)

            if let report = refusal.report {
                ScrollView {
                    VStack(alignment: .leading, spacing: DFSpace.xs) {
                        if !report.hardFindings.isEmpty {
                            sectionTitle("막힌 이유 — 고치기 전에는 보낼 수 없어요", color: DFColor.danger)
                            ForEach(Array(report.hardFindings.enumerated()), id: \.offset) { _, f in
                                findingRow(f, icon: "xmark.octagon.fill", color: DFColor.danger)
                            }
                        }
                        if !report.advisoryFindings.isEmpty {
                            sectionTitle("참고", color: DFColor.warning)
                            ForEach(Array(report.advisoryFindings.enumerated()), id: \.offset) { _, f in
                                findingRow(f, icon: "exclamationmark.triangle.fill", color: DFColor.warning)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
            }

            HStack {
                Spacer()
                Button("닫기", role: .cancel) { onClose() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DFSpace.lg)
        .frame(width: 520)
    }

    private func sectionTitle(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: DFFontSize.s11, weight: .bold))
            .foregroundStyle(color)
            .padding(.top, DFSpace.xs)
    }

    private func findingRow(_ finding: MotionGateFinding, icon: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: DFSpace.xs) {
            Image(systemName: icon)
                .font(.system(size: DFFontSize.s11))
                .foregroundStyle(color)
            Text(finding.koreanDescription)
                .font(.system(size: DFFontSize.s11))
                .fixedSize(horizontal: false, vertical: true)
                .help(finding.message)
        }
    }
}
