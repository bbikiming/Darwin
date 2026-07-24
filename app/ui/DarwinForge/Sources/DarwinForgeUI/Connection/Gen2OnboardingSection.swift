import SwiftUI

/// **Gen2 온보딩 섹션 (2026-07-21, FR-3)** — 연결 마법사의 Gen2 프로파일 전용 패널.
///
/// 사용자가 하는 일: ① 호스트 선택(발견/후보/수동) ② SSH 키 확인(없으면 셋업 명령 복사)
/// ③ sudo 비밀번호 입력(Keychain 저장) ④ "연결 테스트"(체크리스트) — 그 뒤 마법사의
/// 큰 [자동 연결] 버튼이 ⑤ "로봇 세팅"(walklab 기동)까지 진행한다.
struct Gen2OnboardingSection: View {

    let profile: RobotProfile
    @Binding var selectedHost: String
    @ObservedObject var bonjour: BonjourBrowser
    /// 자동 연결 트리거 — 비번 저장 → 체크리스트 자동 실행 → **전체 통과** 시 호출.
    /// 마법사가 connectSSHOnboard 를 넘긴다 (walklab 기동 = 로봇 움직임 — 통과 게이트 필수).
    var onReadyToConnect: () -> Void = {}

    @StateObject private var checklist = RobotChecklistRunner()
    @State private var sudoPassword: String = ""
    @State private var passwordSaved: Bool = false
    @State private var keyExists: Bool = false
    @State private var hostProbes: [String: PortState] = [:]
    @State private var isProbing = false
    @State private var copied = false
    /// 마법사가 메인 창 오버레이(ZStack)로 떠서 SecureField 가 first responder 를
    /// 안정적으로 못 잡으면 문자 키가 메인 창으로 새고 숫자만 입력된다
    /// ([[cockpit-responsive-modal-gotcha]]). @FocusState 로 필드가 키를 붙잡게 한다.
    @FocusState private var sudoFieldFocused: Bool

    enum PortState: Equatable {
        case probing, open(Int), closed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.sm) {
            hostPickerRows
            Divider().background(DFColor.textSecondary.opacity(DFOpacity.subtle))
            keyStatusRow
            sudoPasswordRow
            Divider().background(DFColor.textSecondary.opacity(DFOpacity.subtle))
            checklistSection
        }
        .onAppear {
            bonjour.start()
            keyExists = profile.identityFilePath
                .map { FileManager.default.fileExists(atPath: $0) } ?? false
            passwordSaved = RobotSudoSecretStore.exists(profileId: profile.id)
            if selectedHost.trimmingCharacters(in: .whitespaces).isEmpty {
                selectedHost = profile.defaultHost
            }
            probeCandidates()
        }
    }

    // MARK: - ① 호스트 선택

    private var discoveredHosts: [String] {
        bonjour.discoveredRobots(for: profile).map(\.host)
    }

    /// 발견 호스트(중복 제거) + 정적 후보 — 발견이 최우선.
    private var candidateHosts: [String] {
        var seen = Set<String>()
        return (discoveredHosts + profile.hostCandidates).filter { seen.insert($0).inserted }
    }

    private var hostPickerRows: some View {
        VStack(alignment: .leading, spacing: DFSpace.xs2) {
            HStack(spacing: DFSpace.xs2) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: DFFontSize.s11))
                    .foregroundStyle(DFColor.accent)
                Text("로봇 호스트")
                    .font(DFFont.caption.weight(.semibold))
                Text("(mDNS 발견 → 유선 백업 순)")
                    .font(DFFont.caption)
                    .foregroundStyle(DFColor.textSecondary)
                Spacer()
                Button {
                    probeCandidates()
                } label: {
                    HStack(spacing: DFSpace.xs2) {
                        if isProbing { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text("다시 검색").font(DFFont.caption)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isProbing)
            }
            ForEach(candidateHosts, id: \.self) { host in
                hostRow(host)
            }
            if discoveredHosts.isEmpty {
                Text("mDNS 미발견 — 공유기가 mDNS 를 차단하면 유선 백업(192.168.2.2 / 192.168.123.2)으로 연결하세요.")
                    .font(DFFont.caption)
                    .foregroundStyle(DFColor.textSecondary)
            }
        }
    }

    private func hostRow(_ host: String) -> some View {
        let selected = host == selectedHost
        let viaMDNS = discoveredHosts.contains(host)
        return Button {
            selectedHost = host
        } label: {
            HStack(spacing: DFSpace.xs2) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: DFFontSize.s11))
                    .foregroundStyle(selected ? DFColor.accent : DFColor.textSecondary)
                Text(host)
                    .font(.system(size: DFFontSize.s12, design: .monospaced))
                if viaMDNS {
                    chip("발견됨", tint: DFColor.success)
                }
                Spacer()
                portChip(for: host)
            }
            .padding(.vertical, DFSpace.xs)
            .padding(.horizontal, DFSpace.xs2)
            .background(selected ? DFColor.accent.opacity(DFOpacity.o15) : DFColor.elev2)
            .clipShape(RoundedRectangle(cornerRadius: DFRadius.xs))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("gen2.host.\(host)")
    }

    @ViewBuilder
    private func portChip(for host: String) -> some View {
        switch hostProbes[host] {
        case .probing:
            ProgressView().controlSize(.mini)
        case .open(let rtt):
            chip("SSH \(rtt)ms", tint: DFColor.success)
        case .closed:
            chip("응답 없음", tint: DFColor.textSecondary)
        case nil:
            EmptyView()
        }
    }

    private func chip(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: DFFontSize.s9, weight: .semibold))
            .padding(.horizontal, DFSpace.xs2 - 1)
            .padding(.vertical, DFSpace.micro)
            .background(tint.opacity(DFOpacity.o18))
            .foregroundStyle(tint)
            .clipShape(Capsule())
    }

    private func probeCandidates() {
        isProbing = true
        let hosts = candidateHosts
        for h in hosts { hostProbes[h] = .probing }
        Task { @MainActor in
            defer { isProbing = false }
            await withTaskGroup(of: (String, PortState).self) { group in
                for h in hosts {
                    group.addTask {
                        let r = await NetworkProbe.tcpProbe(
                            host: h, port: DFConnectionConstants.sshPort, timeout: 2.0)
                        if case .open(let rtt) = r { return (h, .open(rtt)) }
                        return (h, .closed)
                    }
                }
                for await (h, state) in group {
                    hostProbes[h] = state
                    // 선택 호스트가 응답 없고 다른 후보가 열려 있으면 자동 승격.
                    if case .open = state, hostProbes[selectedHost] == .closed {
                        selectedHost = h
                    }
                }
            }
        }
    }

    // MARK: - ② SSH 키

    private var keyStatusRow: some View {
        HStack(spacing: DFSpace.xs2) {
            Image(systemName: keyExists ? "key.fill" : "key.slash")
                .font(.system(size: DFFontSize.s11))
                .foregroundStyle(keyExists ? DFColor.success : DFColor.warning)
            Text(keyExists
                 ? "SSH 키 준비됨 — ~/.ssh/\(profile.identityFileName ?? "")"
                 : "SSH 키 없음 — 아래 명령을 Mac 터미널에 붙여넣어 1회 등록")
                .font(DFFont.caption)
                .foregroundStyle(DFColor.textSecondary)
            Spacer()
            if !keyExists {
                Button {
                    let cmd = SSHShell.keyAuthSetupCommand(profile: profile, host: selectedHost)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cmd, forType: .string)
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "복사됨" : "셋업 명령 복사",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(DFFont.caption)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - ③ sudo 비밀번호 (Keychain)

    private var sudoPasswordRow: some View {
        HStack(spacing: DFSpace.xs2) {
            Image(systemName: passwordSaved ? "lock.fill" : "lock.open")
                .font(.system(size: DFFontSize.s11))
                .foregroundStyle(passwordSaved ? DFColor.success : DFColor.warning)
            if passwordSaved {
                Text("sudo 비밀번호 저장됨 (Keychain)")
                    .font(DFFont.caption)
                    .foregroundStyle(DFColor.textSecondary)
                Spacer()
                Button("삭제") {
                    RobotSudoSecretStore.delete(profileId: profile.id)
                    passwordSaved = false
                }
                .buttonStyle(.bordered)
                .font(DFFont.caption)
            } else {
                SecureField("sudo 비밀번호 (로봇 \(profile.sshUser) 계정)", text: $sudoPassword)
                    .textFieldStyle(.roundedBorder)
                    .font(DFFont.caption)
                    .frame(maxWidth: 220)
                    .focused($sudoFieldFocused)
                    .onSubmit(saveSudoPassword)
                    // 오버레이 표시 직후 필드를 first responder 로 — 문자 키 유실 방지.
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            sudoFieldFocused = true
                        }
                    }
                Button("Keychain에 저장", action: saveSudoPassword)
                    .buttonStyle(.bordered)
                    .font(DFFont.caption)
                    .disabled(sudoPassword.isEmpty)
                Spacer()
            }
        }
    }

    /// 비밀번호 저장 + 저장 즉시 체크리스트 자동 실행(무동작 진단) → 전체 통과 시 자동
    /// 연결 시작. 실패 항목이 있으면 멈추고 결과 표시(로봇이 움직이는 기동은 통과 후에만).
    private func saveSudoPassword() {
        let pw = sudoPassword
        guard !pw.isEmpty else { return }
        if RobotSudoSecretStore.save(password: pw, profileId: profile.id) {
            passwordSaved = true
            sudoPassword = ""
            sudoFieldFocused = false
            Task {
                await checklist.run(profile: profile, host: selectedHost)
                if checklist.allPassed { onReadyToConnect() }
            }
        }
    }

    // MARK: - ④ 연결 테스트 체크리스트

    private var checklistSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.xs2) {
            HStack(spacing: DFSpace.xs2) {
                Image(systemName: "checklist")
                    .font(.system(size: DFFontSize.s11))
                    .foregroundStyle(DFColor.accent)
                Text("연결 테스트")
                    .font(DFFont.caption.weight(.semibold))
                if checklist.allPassed {
                    chip("전체 통과", tint: DFColor.success)
                }
                Spacer()
                Button {
                    Task { await checklist.run(profile: profile, host: selectedHost) }
                } label: {
                    HStack(spacing: DFSpace.xs2) {
                        if checklist.isRunning { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "stethoscope") }
                        Text("테스트 실행").font(DFFont.caption)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(checklist.isRunning)
                .accessibilityIdentifier("gen2.checklist.run")
            }
            ForEach(checklist.outcomes) { outcome in
                HStack(alignment: .top, spacing: DFSpace.xs2) {
                    Image(systemName: outcome.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: DFFontSize.s11))
                        .foregroundStyle(outcome.passed ? DFColor.success : DFColor.danger)
                    Text(outcome.check.title)
                        .font(DFFont.caption.weight(.semibold))
                    Text(outcome.detail)
                        .font(DFFont.caption)
                        .foregroundStyle(DFColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
            }
            if let running = checklist.runningCheck {
                HStack(spacing: DFSpace.xs2) {
                    ProgressView().controlSize(.mini)
                    Text("\(running.title) 확인 중…")
                        .font(DFFont.caption)
                        .foregroundStyle(DFColor.textSecondary)
                }
            }
        }
    }
}
