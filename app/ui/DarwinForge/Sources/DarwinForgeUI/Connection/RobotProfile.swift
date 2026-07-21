import Foundation

/// **로봇 프로파일 (2026-07-21, Gen2 무선 SSH 지원)** — 기종별 연결 파라미터의 단일 정의.
///
/// 종전엔 OP2 상수(`192.168.123.1`, 계정 `robotis`, RSA 키, passwordless sudo)가
/// 연결 스택 전반에 하드코딩돼 있어, 자체 제작 Gen2(ODROID-M2 ARM64, `darwin-m2.local`,
/// 계정 `yuseok`, ed25519 키, 비밀번호 sudo)를 붙일 수 없었다. 본 구조체가 기종 차이를
/// 한 곳에 모으고, `RemoteShell`/`RobotSetupCommand`/연결 마법사가 이를 주입받는다.
///
/// # 비유
/// 여러 프린터를 쓰는 사무실의 "프린터 드라이버 프로파일"과 같다 — 어떤 프린터든
/// 인쇄(조종) 버튼은 같지만, 주소·인증·용지함 구성은 프로파일이 알고 있다.
public struct RobotProfile: Identifiable, Equatable, Sendable {

    /// sudo 실행 방식 — 로봇 계정의 sudoers 구성에 따라 다르다.
    public enum SudoMode: String, Sendable, Equatable {
        /// OP2: NOPASSWD sudoers — `sudo -n` 이 즉시 통과.
        case passwordless
        /// Gen2: 비밀번호 필요 — `sudo -S`(stdin) 워밍업 후 티켓 재사용.
        case password
    }

    public let id: String
    /// UI 표기명 (한국어).
    public let displayName: String
    /// SSH 계정.
    public let sshUser: String
    /// 전용 SSH 키 파일명 (`~/.ssh/` 아래). nil 이면 ssh 기본 키 탐색.
    public let identityFileName: String?
    /// 구형 OpenSSH 5.x 호환(+ssh-rsa) 필요 여부 — OP2 만 true.
    public let legacyServerCompat: Bool
    /// 접속 호스트 후보 (우선순위 순). 첫 항목이 기본값.
    public let hostCandidates: [String]
    /// mDNS(`_ssh._tcp`) 서비스명 prefix — 발견 시 이 프로파일로 자동 매칭.
    public let mdnsNamePrefixes: [String]
    /// 프레임워크 루트 후보 (로봇 셸 기준 경로 조각, 우선순위 순).
    /// `$HOME` 은 로봇 측 셸이 확장한다.
    public let frameworkRootCandidates: [String]
    /// demo 바이너리명 후보 (우선순위 순) — OP2 는 `demo-pilot` 우선, Gen2 는 `demo`.
    public let demoBinaryNames: [String]
    /// WalkLab 성공 버전 판정 마커 — 바이너리 안에 **모두** 존재해야 기동 허용.
    /// OP2: 주입 로그 문장. Gen2(ARM64 포트, 2026-07-21 실기 확인): 주입 문장이 없고
    /// 클래스명 + ACK 파일 경로 문자열이 정본.
    public let demoPatchMarkers: [String]
    public let sudoMode: SudoMode
    /// CM 보드 시리얼 디바이스 경로.
    public let serialDevice: String
    /// 카메라 디바이스 경로 (udev 별칭 포함).
    public let cameraDevice: String
    /// `file` 판정에서 요구할 아키텍처 토큰 (예: "aarch64"). nil 이면 존재만 확인.
    public let expectedArchToken: String?
    /// 부팅 자동실행 systemd 유닛명 (예: "darwin-demo"). 세팅 시 `systemctl stop` 으로
    /// 정지(killall 은 Restart=on-failure 재스폰 위험 — 2026-07-21 실기 확인), 실패 시
    /// `systemctl start` 로 원상 복구. nil = 자동실행 없음(OP2).
    public let bootAutostartUnit: String?
    /// LAN(5530 forge-bridge) 경로 지원 여부 — Gen2 는 SSH 온보드 전용.
    public let supportsLanBridge: Bool

    // MARK: - 프리셋

    /// ROBOTIS DARwIn-OP2 (기존 동작 보존 — 종전 하드코딩 값과 동일해야 한다).
    public static let op2 = RobotProfile(
        id: "op2",
        displayName: "DARwIn-OP2 (ROBOTIS)",
        sshUser: "robotis",
        identityFileName: "id_rsa_darwin",
        legacyServerCompat: true,
        hostCandidates: [DFConnectionConstants.robotEthernetIP],
        mdnsNamePrefixes: [],
        frameworkRootCandidates: ["$HOME/Framework", "$HOME/darwin", "/darwin", "/robotis"],
        demoBinaryNames: ["demo-pilot", "demo"],
        demoPatchMarkers: ["ROBOTIS onboard brokerage, switch fix"],
        sudoMode: .passwordless,
        serialDevice: "/dev/ttyUSB0",
        cameraDevice: "/dev/video0",
        expectedArchToken: nil,
        bootAutostartUnit: nil,
        supportsLanBridge: true
    )

    /// 자체 제작 Darwin OP Gen2 (ODROID-M2, Ubuntu 22.04 ARM64) — 2026-07-20 실기 프로파일.
    ///
    /// 실측 값 (Darwin_op_gen2 저장소 기준):
    ///   - mDNS `darwin-m2.local`(avahi) 이 무선 1차 주소, 유선 백업 192.168.2.2/123.2.
    ///   - 계정 `yuseok`, 공개키 `~/.ssh/id_ed25519_darwinop`, sudo 는 비밀번호 필요.
    ///   - 프레임워크 `/home/yuseok/darwin`(v1.6.0 ARM64), `/robotis` 심볼릭 링크 존재.
    ///   - 패치 demo 바이너리명은 `demo`(`demo-pilot` 아님), aarch64.
    ///   - 카메라 `/dev/video99`(udev 별칭, Logitech C905), CM730 `/dev/ttyUSB0`.
    ///   - 부팅 시 rc.local 류가 demo 를 root 로 자동 기동 — 세팅 전 kill 필요.
    public static let gen2 = RobotProfile(
        id: "gen2-m2",
        displayName: "Darwin OP Gen2 (darwin-m2)",
        sshUser: "yuseok",
        identityFileName: "id_ed25519_darwinop",
        legacyServerCompat: false,
        hostCandidates: ["darwin-m2.local", "192.168.2.2", "192.168.123.2"],
        mdnsNamePrefixes: ["darwin-m2"],
        frameworkRootCandidates: ["$HOME/darwin", "/robotis", "$HOME/Framework", "/darwin"],
        demoBinaryNames: ["demo", "demo-pilot"],
        // 2026-07-21 실기 strings 확인: ARM64 포트엔 OP2 주입 문장이 없다 — 클래스명 +
        // 14-token ACK 파일 경로가 브로커리지 포함의 정본 증거.
        demoPatchMarkers: ["WalkLabBrokerage", "/tmp/df-walklab-ack"],
        sudoMode: .password,
        serialDevice: "/dev/ttyUSB0",
        cameraDevice: "/dev/video99",
        expectedArchToken: "aarch64",
        bootAutostartUnit: "darwin-demo",
        supportsLanBridge: false
    )

    public static let all: [RobotProfile] = [.op2, .gen2]

    /// UserDefaults / AppStorage 공유 키 — 마법사 선택과 RemoteShell 초기화가 함께 사용.
    public static let persistenceKey = "df.connection.robotProfile"

    public static func byId(_ id: String) -> RobotProfile? {
        all.first(where: { $0.id == id })
    }

    /// 마지막으로 선택된 프로파일 (미선택/미상이면 OP2 — 기존 동작 보존).
    public static func persisted(defaults: UserDefaults = .standard) -> RobotProfile {
        byId(defaults.string(forKey: persistenceKey) ?? "") ?? .op2
    }

    // MARK: - 파생 값

    /// 기본 접속 호스트 — 후보 1순위.
    public var defaultHost: String {
        hostCandidates.first ?? DFConnectionConstants.robotEthernetIP
    }

    /// 부팅 자동실행 demo 기종 여부 — 세팅 실패 시 원상 복구 대상.
    public var bootAutostartsDemo: Bool { bootAutostartUnit != nil }

    /// demo 디렉터리 후보 (프레임워크 루트 + 고정 하위 경로).
    public var demoSearchDirs: [String] {
        frameworkRootCandidates.map { "\($0)/Linux/project/demo" }
    }

    /// 전용 SSH 키의 Mac 측 절대경로 (파일 존재 여부와 무관).
    public var identityFilePath: String? {
        identityFileName.map {
            (NSHomeDirectory() as NSString).appendingPathComponent(".ssh/\($0)")
        }
    }

    /// 이 프로파일의 SSH 옵션 — `SSHShell.defaultOptions()` 의 프로파일 인식 버전.
    /// OP2 기본값과의 패리티: id_rsa_darwin 존재 시에만 identity + multiplex (종전 동일).
    /// - Parameter fileExists: 테스트 주입용 존재 검사 (기본 FileManager).
    public func sshOptions(
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> SSHShell.SSHOptions {
        let identity = identityFilePath.flatMap { fileExists($0) ? $0 : nil }
        return SSHShell.SSHOptions(
            identityFile: identity,
            legacyServerCompat: legacyServerCompat,
            multiplex: identity != nil
        )
    }

    // MARK: - sudo 래핑 (Gen2 비밀번호 sudo)

    /// 이 명령이 sudo 워밍업 래핑을 요구하는가 — 비밀번호 sudo 프로파일 + `sudo` 포함 명령.
    public func requiresSudoPassword(for command: String) -> Bool {
        sudoMode == .password && command.contains("sudo")
    }

    /// **sudo 티켓 워밍업 prefix** — Gen2 실기 요구 패턴(`echo <pw> | sudo -S`)의 안전판.
    ///
    /// `sudo -S -p '' -v` 가 ssh stdin 으로 전달된 비밀번호 한 줄을 읽어 sudo 타임스탬프
    /// 티켓을 갱신한다. 같은 셸(ppid) 안의 후속 `sudo`/`sudo -n` 호출은 티켓을 재사용해
    /// 비밀번호 없이 통과 — 기존 OP2 스크립트의 sudo 호출부를 **수정 없이** 재사용할 수 있다.
    /// 비밀번호가 틀리면 워밍업이 실패하고 후속 sudo 도 즉시 실패(무한 대기 없음 — TTY 부재).
    public static let sudoWarmupPrefix = "sudo -S -p '' -v 2>/dev/null\n"

    /// 명령을 프로파일에 맞게 준비 — 필요 시 sudo 워밍업 prefix + stdin 비밀번호.
    /// 순수 함수 (테스트 가능). 비밀번호가 필요한데 없으면 `missingSudoPassword=true`.
    public func preparedCommand(
        _ command: String,
        sudoPassword: String?
    ) -> (command: String, stdin: String?, missingSudoPassword: Bool) {
        guard requiresSudoPassword(for: command) else {
            return (command, nil, false)
        }
        guard let pw = sudoPassword, !pw.isEmpty else {
            return (command, nil, true)
        }
        return (Self.sudoWarmupPrefix + command, pw + "\n", false)
    }

    // MARK: - mDNS 매칭 (FR-2)

    /// Bonjour `_ssh._tcp` 서비스명이 어느 프로파일의 로봇인지 판정 (순수 함수).
    /// 대소문자 무시 prefix 매칭 — avahi 기본 서비스명은 호스트네임(`darwin-m2`).
    public static func matching(bonjourServiceName name: String) -> RobotProfile? {
        let lowered = name.lowercased()
        return all.first { profile in
            profile.mdnsNamePrefixes.contains { lowered.hasPrefix($0.lowercased()) }
        }
    }
}
