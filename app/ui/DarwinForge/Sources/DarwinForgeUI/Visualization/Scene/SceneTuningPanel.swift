import SwiftUI

/// 뷰포트 오버레이 — 조명·머티리얼 라이브 튜닝 슬라이더.
///
/// `ViewportControls`(우상단 카메라 칩)의 토글로 노출. `SceneTuning.shared` 에 바인딩하며
/// 변경은 `RobotSceneCoordinator` 의 Combine 구독을 통해 모든 활성 3D 씬에 즉시 반영된다.
struct SceneTuningPanel: View {
    @ObservedObject private var tuning = SceneTuning.shared
    @ObservedObject private var quality = ViewportQualityStore.shared
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.sm) {
            header

            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.md) {
                    qualityGroup
                    group("조명") {
                        row("Key 강도", $tuning.keyIntensity, 0...1200, "%.0f")
                        row("Rim 강도", $tuning.rimIntensity, 0...600, "%.0f")
                        row("IBL 강도", $tuning.iblIntensity, 0...2.0)
                        row("그림자 부드러움", $tuning.shadowRadius, 0...20, "%.1f")
                    }
                    group("머티리얼") {
                        row("흰 쉘 거칠기 (몸체·머리·전완)", $tuning.whiteShellRoughness, 0...1.0)
                        row("알루미늄 metalness", $tuning.aluminumMetalness, 0...1.0)
                        row("알루미늄 거칠기", $tuning.aluminumRoughness, 0...1.0)
                    }
                    group("바닥") {
                        row("바닥 밝기", $tuning.floorBrightness, 0...0.5)
                        row("바닥 거칠기", $tuning.floorRoughness, 0...1.0)
                    }
                }
                .padding(.trailing, DFSpace.xs)
            }
            .frame(maxHeight: 380)
        }
        .padding(DFSpace.md)
        .frame(width: 280)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(DFColor.textSecondary.opacity(DFOpacity.o20), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
    }

    // MARK: - 구성요소

    private var header: some View {
        HStack(spacing: DFSpace.xs) {
            Image(systemName: "slider.horizontal.3")
            Text("그래픽·조명")
                .font(DFFont.caption.bold())
            Spacer()
            Button {
                tuning.resetToDefaults()
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.plain)
            .help("기본값으로 복원")
            Button {
                isPresented = false
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .help("닫기")
        }
        .foregroundStyle(DFColor.textPrimary)
        .font(DFFont.caption)
    }

    /// 그래픽 품질 — PC 사양에 맞춰 고르는 단계 + 프레임 표시.
    private var qualityGroup: some View {
        group("그래픽 품질") {
            Picker("그래픽 품질", selection: $quality.setting) {
                ForEach(ViewportQualitySetting.allCases) { setting in
                    Text(setting.label).tag(setting)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            Text(qualitySummary)
                .font(DFFont.caption)
                .foregroundStyle(DFColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("프레임 표시", isOn: $quality.showStatistics)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(DFFont.caption)
            Toggle("조작 중 품질 낮추기", isOn: $quality.reduceWhileInteracting)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(DFFont.caption)
                .help("드래그·줌 하는 동안만 안티앨리어싱과 그림자 품질을 낮춥니다")
        }
        .onAppear { quality.refreshEnvironment() }
    }

    private var qualitySummary: String {
        let p = quality.profile
        let aa: String
        switch p.antialiasing {
        case .none: aa = "안티앨리어싱 없음"
        case .multisampling2X: aa = "안티앨리어싱 2배"
        default: aa = "안티앨리어싱 4배"
        }
        let shadow = p.shadows ? "그림자 \(Int(p.shadowMapSize))" : "그림자 끔"
        let prefix = quality.setting == .auto ? "자동 → \(p.level.label): " : ""
        return "\(prefix)\(aa) · 최대 \(p.framesPerSecond)fps · \(shadow)"
    }

    @ViewBuilder
    private func group<Content: View>(_ title: String,
                                      @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.xs) {
            Text(title)
                .font(DFFont.caption.bold())
                .foregroundStyle(DFColor.textSecondary)
            content()
        }
    }

    private func row(_ label: String,
                     _ value: Binding<Double>,
                     _ range: ClosedRange<Double>,
                     _ fmt: String = "%.2f") -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(label)
                    .font(DFFont.caption)
                    .foregroundStyle(DFColor.textPrimary)
                Spacer()
                Text(String(format: fmt, value.wrappedValue))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(DFColor.textSecondary)
            }
            Slider(value: value, in: range)
                .controlSize(.mini)
        }
    }
}
