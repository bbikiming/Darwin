import Foundation

/// **연결 테스트 체크리스트 (2026-07-21, Gen2 FR-3)** — 프로파일 기반 사전 점검.
///
/// 연결 마법사의 "연결 테스트" 버튼이 실행한다. 각 항목은 독립된 SSH 명령 + 순수 파서로
/// 구성돼 통과/실패를 개별 UI 로 보여준다. 명령 빌더와 파서는 모두 순수 함수 — 단위 테스트
/// 로 검증하고, 실제 SSH 실행은 `RobotChecklistRunner` 가 담당한다.
public enum RobotConnectionCheck: String, CaseIterable, Identifiable, Sendable {
    case ssh            // SSH 도달 + 키 인증
    case sudo           // sudo 동작 (Gen2: 비밀번호 + 티켓 재사용)
    case framework      // 프레임워크 루트 존재
    case demoBinary     // 패치 demo 존재 + 아키텍처(file) 판정
    case cm730          // CM 보드 시리얼 디바이스
    case camera         // 카메라 디바이스
    case tmpWrite       // /tmp 쓰기 권한 (df-pilot-mode 생성 가능)

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ssh:        return "SSH 도달 + 키 인증"
        case .sudo:       return "sudo 동작"
        case .framework:  return "프레임워크 존재"
        case .demoBinary: return "패치 demo 바이너리"
        case .cm730:      return "CM 보드 (시리얼)"
        case .camera:     return "카메라"
        case .tmpWrite:   return "/tmp 쓰기 권한"
        }
    }
}

/// 한 항목의 판정 결과.
public struct RobotCheckOutcome: Identifiable, Equatable, Sendable {
    public let check: RobotConnectionCheck
    public let passed: Bool
    public let detail: String
    public var id: String { check.rawValue }

    public init(check: RobotConnectionCheck, passed: Bool, detail: String) {
        self.check = check
        self.passed = passed
        self.detail = detail
    }
}

public enum RobotConnectionChecklist {

    // MARK: - 명령 빌더 (순수 함수)

    /// 항목별 로봇 측 셸 명령. 출력은 `DF_*=` 마커로 머신 파싱한다.
    public static func command(for check: RobotConnectionCheck,
                               profile: RobotProfile) -> String {
        switch check {
        case .ssh:
            return "echo DF_SSH=ok && uname -m"

        case .sudo:
            switch profile.sudoMode {
            case .password:
                // 워밍업(-S 비번 stdin) + 티켓 재사용(-n) 둘 다 검증 — 실제 세팅 스크립트가
                // 이 순서(워밍업 → 기존 sudo 호출부)로 동작하므로 같은 경로를 점검한다.
                return "sudo -S -p '' -v 2>/dev/null && sudo -n true 2>/dev/null" +
                       " && echo DF_SUDO=ok || echo DF_SUDO=fail"
            case .passwordless:
                return "sudo -n true 2>/dev/null && echo DF_SUDO=ok || echo DF_SUDO=fail"
            }

        case .framework:
            let dirs = profile.frameworkRootCandidates
                .map { "\"\($0)\"" }.joined(separator: " ")
            return """
            FW=""; for d in \(dirs); do \
            if [ -d "$d/Linux/project" ]; then FW="$d"; break; fi; done; \
            if [ -n "$FW" ]; then echo "DF_FRAMEWORK=$FW"; else echo "DF_FRAMEWORK=missing"; fi
            """

        case .demoBinary:
            let candidates = demoBinaryCandidatePaths(profile: profile)
                .map { "\"\($0)\"" }.joined(separator: " ")
            // 성공 버전 마커는 프로파일 정의 (기동 게이트와 동일 기준 — 판정 어긋남 방지).
            let markerChain = profile.demoPatchMarkers
                .map { "grep -qa \"\($0)\" \"$BIN\" 2>/dev/null" }
                .joined(separator: " && ")
            return """
            BIN=""; for b in \(candidates); do \
            if [ -x "$b" ]; then BIN="$b"; break; fi; done; \
            if [ -z "$BIN" ]; then echo "DF_DEMO=missing"; else \
            echo "DF_DEMO=$BIN"; \
            echo "DF_DEMO_FILE=$(file -b "$BIN" 2>/dev/null | head -1)"; \
            if \(markerChain); \
            then echo "DF_DEMO_PATCH=ok"; else echo "DF_DEMO_PATCH=missing"; fi; fi
            """

        case .cm730:
            return "[ -e \(profile.serialDevice) ] && echo DF_TTY=ok || echo DF_TTY=missing"

        case .camera:
            return "[ -e \(profile.cameraDevice) ] && echo DF_CAM=ok || echo DF_CAM=missing"

        case .tmpWrite:
            // 잔존 root 소유 /tmp/df-pilot-mode 는 sticky /tmp 에서 덮어쓰기가 거부돼
            // walklab 진입을 침묵 실패시킨다 — 존재+비쓰기면 명시적으로 잡아낸다.
            return """
            if [ -e /tmp/df-pilot-mode ] && [ ! -w /tmp/df-pilot-mode ]; then \
            echo DF_TMP=mode_file_locked; \
            elif touch /tmp/df-conncheck.$$ 2>/dev/null && rm -f /tmp/df-conncheck.$$ 2>/dev/null; then \
            echo DF_TMP=ok; else echo DF_TMP=fail; fi
            """
        }
    }

    /// demo 바이너리 절대경로 후보 — 바이너리명 우선순위 × 디렉터리 우선순위 (FR-1 주입).
    public static func demoBinaryCandidatePaths(profile: RobotProfile) -> [String] {
        profile.demoBinaryNames.flatMap { name in
            profile.demoSearchDirs.map { "\($0)/\(name)" }
        }
    }

    /// 이 항목 실행에 sudo 비밀번호 stdin 이 필요한가.
    public static func needsSudoPassword(_ check: RobotConnectionCheck,
                                         profile: RobotProfile) -> Bool {
        check == .sudo && profile.sudoMode == .password
    }

    // MARK: - 파서 (순수 함수)

    /// SSH 출력 → 판정. 출력이 비면 실패(도달 불가)로 본다.
    public static func evaluate(_ check: RobotConnectionCheck,
                                profile: RobotProfile,
                                output: String) -> RobotCheckOutcome {
        let markers = markerMap(output)
        switch check {
        case .ssh:
            if markers["DF_SSH"] == "ok" {
                let arch = output
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .last(where: { !$0.isEmpty && !$0.hasPrefix("DF_") && !$0.hasPrefix("---") })
                return RobotCheckOutcome(check: check, passed: true,
                                         detail: "인증 성공" + (arch.map { " · \($0)" } ?? ""))
            }
            return RobotCheckOutcome(check: check, passed: false,
                                     detail: "SSH 응답 없음 — 전원·네트워크·키 등록 확인")

        case .sudo:
            if markers["DF_SUDO"] == "ok" {
                return RobotCheckOutcome(check: check, passed: true, detail: "sudo 티켓 확보 OK")
            }
            let hint = profile.sudoMode == .password
                ? "비밀번호가 틀렸거나 미저장 — 마법사에서 sudo 비밀번호 재입력"
                : "NOPASSWD sudoers 미구성 — 마스터 셋업 필요"
            return RobotCheckOutcome(check: check, passed: false, detail: hint)

        case .framework:
            if let path = markers["DF_FRAMEWORK"], path != "missing" {
                return RobotCheckOutcome(check: check, passed: true, detail: path)
            }
            return RobotCheckOutcome(
                check: check, passed: false,
                detail: "후보 없음 — \(profile.frameworkRootCandidates.joined(separator: ", "))")

        case .demoBinary:
            guard let bin = markers["DF_DEMO"], bin != "missing" else {
                return RobotCheckOutcome(check: check, passed: false,
                                         detail: "demo 바이너리 없음 — 로봇 측 빌드/배포 확인")
            }
            let fileInfo = markers["DF_DEMO_FILE"] ?? ""
            let patchOK = markers["DF_DEMO_PATCH"] == "ok"
            if let arch = profile.expectedArchToken,
               !fileInfo.lowercased().contains(arch.lowercased()) {
                return RobotCheckOutcome(
                    check: check, passed: false,
                    detail: "\(bin) — \(arch) 아님 (\(fileInfo.isEmpty ? "file 판정 불가" : fileInfo))")
            }
            let patchNote = patchOK ? "" : " · ⚠ WalkLab 패치 마커 없음(재빌드 필요할 수 있음)"
            return RobotCheckOutcome(check: check, passed: true, detail: bin + patchNote)

        case .cm730:
            if markers["DF_TTY"] == "ok" {
                return RobotCheckOutcome(check: check, passed: true, detail: profile.serialDevice)
            }
            return RobotCheckOutcome(check: check, passed: false,
                                     detail: "\(profile.serialDevice) 없음 — USB 허브/케이블 확인")

        case .camera:
            if markers["DF_CAM"] == "ok" {
                return RobotCheckOutcome(check: check, passed: true, detail: profile.cameraDevice)
            }
            return RobotCheckOutcome(check: check, passed: false,
                                     detail: "\(profile.cameraDevice) 없음 — 카메라 연결/udev 확인")

        case .tmpWrite:
            switch markers["DF_TMP"] {
            case "ok":
                return RobotCheckOutcome(check: check, passed: true, detail: "/tmp 쓰기 OK")
            case "mode_file_locked":
                return RobotCheckOutcome(
                    check: check, passed: false,
                    detail: "root 소유 /tmp/df-pilot-mode 잔존 — 세팅 시 자동 정리 시도(sudo 필요)")
            default:
                return RobotCheckOutcome(check: check, passed: false,
                                         detail: "/tmp 쓰기 실패 — 파일시스템/권한 확인")
            }
        }
    }

    /// `DF_KEY=value` 라인들을 dict 로 (마지막 값 승리 — stderr 혼입에 견고).
    /// CRLF 주의: Swift 의 `\r\n` 은 단일 grapheme — 문자 단위 split 은 CRLF 를 못 자른다
    /// (Ally 감사 H3 재발 방지). `components(separatedBy: .newlines)` 가 정답.
    static func markerMap(_ output: String) -> [String: String] {
        var map: [String: String] = [:]
        for raw in output.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("DF_"), let eq = line.firstIndex(of: "=") else { continue }
            map[String(line[line.startIndex..<eq])] = String(line[line.index(after: eq)...])
        }
        return map
    }
}

// MARK: - 실행기

/// 체크리스트를 순차 실행하고 결과를 publish — 연결 마법사 Gen2 섹션이 관찰.
@MainActor
public final class RobotChecklistRunner: ObservableObject {

    @Published public private(set) var outcomes: [RobotCheckOutcome] = []
    @Published public private(set) var isRunning = false
    @Published public private(set) var runningCheck: RobotConnectionCheck?

    /// sudo 비밀번호 공급자 — 기본 Keychain. 테스트 주입 가능.
    public var sudoPasswordProvider: (String) -> String? = {
        RobotSudoSecretStore.load(profileId: $0)
    }

    public init() {}

    public var allPassed: Bool {
        !outcomes.isEmpty && outcomes.allSatisfy(\.passed)
    }

    /// 전체 항목 순차 실행. SSH 항목이 실패하면 나머지는 도달 불가로 즉시 실패 처리.
    public func run(profile: RobotProfile, host: String) async {
        guard !isRunning else { return }
        isRunning = true
        outcomes = []
        defer { isRunning = false; runningCheck = nil }

        for check in RobotConnectionCheck.allCases {
            runningCheck = check
            // SSH 실패 후에는 원격 실행이 무의미 — 명확한 사유로 채운다.
            if check != .ssh, let sshOutcome = outcomes.first(where: { $0.check == .ssh }),
               !sshOutcome.passed {
                outcomes.append(RobotCheckOutcome(
                    check: check, passed: false, detail: "SSH 미도달 — 선행 항목 해결 필요"))
                continue
            }
            let command = RobotConnectionChecklist.command(for: check, profile: profile)
            let stdin: String? = RobotConnectionChecklist.needsSudoPassword(check, profile: profile)
                ? sudoPasswordProvider(profile.id).map { $0 + "\n" }
                : nil
            if RobotConnectionChecklist.needsSudoPassword(check, profile: profile), stdin == nil {
                outcomes.append(RobotCheckOutcome(
                    check: check, passed: false,
                    detail: "sudo 비밀번호 미저장 — 아래 입력란에서 저장 후 다시 테스트"))
                continue
            }
            let result = try? await SSHShell.run(
                command: command,
                host: host,
                user: profile.sshUser,
                timeoutSeconds: 8,
                options: profile.sshOptions(),
                stdin: stdin
            )
            let output = result.map { $0.stdout + "\n" + $0.stderr } ?? ""
            outcomes.append(
                RobotConnectionChecklist.evaluate(check, profile: profile, output: output))
        }
    }
}
