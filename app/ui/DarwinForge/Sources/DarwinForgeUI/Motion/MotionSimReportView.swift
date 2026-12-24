import ForgeCore
import SwiftUI

/// 시뮬 검사 결과 시트 — "공식 원본 N번을 물리 시뮬레이션에서 돌리면 서서 끝나는가".
struct MotionSimReportView: View {
    let sheet: MotionSimSheet
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.md) {
            header
            switch sheet.outcome {
            case .failure(let message):
                Text(message)
                    .font(.system(size: DFFontSize.s12))
                    .fixedSize(horizontal: false, vertical: true)
            case .report(let report):
                Text(Self.summary(report))
                    .font(.system(size: DFFontSize.s12))
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: DFSpace.sm) {
                        ForEach(Array(report.pages.enumerated()), id: \.offset) { _, page in
                            pageRow(page, isTarget: page.page == report.page)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
                Text(Self.caveat(report))
                    .font(DFFont.caption)
                    .foregroundStyle(DFColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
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

    private var header: some View {
        HStack(spacing: DFSpace.sm) {
            Image(systemName: Self.icon(sheet.outcome))
                .foregroundStyle(Self.color(sheet.outcome))
                .accessibilityHidden(true)
            Text(Self.title(sheet))
                .font(DFFont.bodyEmph)
            Spacer()
            Text("시뮬레이션 · 로봇 미전송")
                .font(.system(size: DFFontSize.s10, weight: .semibold))
                .foregroundStyle(DFColor.textSecondary)
                .padding(.horizontal, DFSpace.sm)
                .padding(.vertical, DFSpace.xs2)
                .background(DFColor.elev2)
                .clipShape(Capsule())
                .help("Mac 안에서 물리 계산만 합니다. 로봇에는 아무것도 보내지 않아요.")
        }
    }

    private func pageRow(_ page: MotionSimPage, isTarget: Bool) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.xs2) {
            HStack(spacing: DFSpace.sm) {
                Text("\(page.page)번 \(page.name)")
                    .font(.system(size: DFFontSize.s12, weight: isTarget ? .semibold : .regular))
                if !isTarget {
                    Text("앞 동작")
                        .font(.system(size: DFFontSize.s10))
                        .foregroundStyle(DFColor.textSecondary)
                }
                Spacer()
                DFStatusPill(page.upright ? "서서 끝남" : "넘어짐",
                             severity: page.upright ? .success : .danger,
                             icon: page.upright ? "checkmark.circle.fill" : "xmark.octagon.fill",
                             compact: true)
            }
            Text(Self.detail(page))
                .font(.system(size: DFFontSize.s11, design: .monospaced))
                .foregroundStyle(DFColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DFSpace.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DFColor.elev2)
        .clipShape(RoundedRectangle(cornerRadius: DFRadius.sm))
    }

    // MARK: - 문장 (시험할 수 있게 순수 함수로)

    static func title(_ sheet: MotionSimSheet) -> String {
        switch sheet.outcome {
        case .failure: return "공식 원본 \(sheet.page)번 — 시뮬레이션 실패"
        case .report(let r) where !r.trustworthy: return "공식 원본 \(sheet.page)번 — 결과를 믿을 수 없어요"
        case .report(let r): return "공식 원본 \(sheet.page)번 — " + (r.passed ? "서서 끝나요" : "넘어져요")
        }
    }

    static func icon(_ outcome: MotionSimSheet.Outcome) -> String {
        switch outcome {
        case .failure: return "exclamationmark.triangle.fill"
        case .report(let r) where !r.trustworthy: return "exclamationmark.triangle.fill"
        case .report(let r): return r.passed ? "checkmark.seal.fill" : "figure.fall"
        }
    }

    static func color(_ outcome: MotionSimSheet.Outcome) -> Color {
        switch outcome {
        case .failure: return DFColor.warning
        case .report(let r) where !r.trustworthy: return DFColor.warning
        case .report(let r): return r.passed ? DFColor.success : DFColor.danger
        }
    }

    static func startLabel(_ start: String) -> String {
        switch start {
        case "prone": return "엎드린 자세"
        case "supine": return "누운 자세"
        default: return "선 자세"
        }
    }

    static func summary(_ report: MotionSimReport) -> String {
        if !report.trustworthy {
            return "계산 중 수치 경고가 \(report.warnings)번 났어요. 이 결과로 판단하지 마세요."
        }
        let context = report.pages.count > 1
            ? "\(startLabel(report.start))에서 \(report.pages.map { String($0.page) }.joined(separator: " → "))번 순서로 재생했어요."
            : "\(startLabel(report.start))에서 이 동작만 재생했어요."
        let verdict = report.passed
            ? "끝까지 서 있었어요."
            : "도중에 넘어지거나 서지 못한 채 끝났어요."
        return context + " " + verdict
    }

    static func detail(_ page: MotionSimPage) -> String {
        // 두 줄로 나눈다 — 한 줄이면 시트 폭(520)에서 마지막 값만 다음 줄로 떨어진다(실제 화면에서 확인).
        String(format: "재생 %.1f초 · 최대 기울기 %.0f° · 끝 높이 %.0f cm\n최대 토크 %.1f N·m · 토크 한계에 닿은 시간 %.1f초",
               page.seconds, page.maxTiltDeg, page.endHeight * 100, page.maxTorque, page.saturatedSeconds)
    }

    static func caveat(_ report: MotionSimReport) -> String {
        var lines = [
            "ROBOTIS 공식 동작 파일의 원본 쪽을 돌린 결과예요. 이 화면에 보이는 편집용 동작과는 값이 다를 수 있어요.",
            "모델은 아직 실제 로봇으로 보정하지 않은 초판이라, 통과가 실기 성공을 보장하지는 않아요.",
        ]
        if !report.inReferenceSet {
            lines.insert("이 쪽은 검증된 기준 시나리오에 없어서, 선 자세에서 이 쪽만 돌렸어요. 실제로는 다른 자세에서 시작하는 동작일 수 있어요.", at: 0)
        }
        return lines.joined(separator: "\n")
    }
}
