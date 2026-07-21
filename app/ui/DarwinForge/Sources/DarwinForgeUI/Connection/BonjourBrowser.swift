import Foundation
import ForgeCore
import Network

/// `_forge._tcp` Bonjour service를 같은 네트워크에서 자동 검색.
/// 로봇 내장 PC가 `forge serve --advertise` (향후) 또는 별도 dns-sd로 광고하면
/// 같은 네트워크의 Mac이 IP 입력 없이 클릭 한 번으로 연결.
@MainActor
public final class BonjourBrowser: ObservableObject {

    public struct Discovered: Identifiable, Equatable, Hashable {
        public let id: String
        public let serviceName: String
        public let host: String
        public let port: UInt16
    }

    @Published public private(set) var discovered: [Discovered] = []
    /// **`_ssh._tcp` 발견 목록 (2026-07-21, Gen2 FR-2)** — avahi 가동 로봇(darwin-m2 등).
    /// `_forge._tcp`(레거시 브리지 광고)와 분리 — 소비처가 프로파일 매칭으로 필터한다.
    @Published public private(set) var discoveredSSH: [Discovered] = []
    @Published public private(set) var isBrowsing: Bool = false

    private var browser: NWBrowser?
    private var sshBrowser: NWBrowser?

    public init() {}

    public func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true

        // v1.11.2 (2026-05-18): CI Swift 5.9 strict concurrency 호환 — inner Task
        // closure 에서 outer `[weak self]` 재캡쳐 시 error. Task closure 자체에
        // `[weak self]` 명시.
        let b = NWBrowser(
            for: .bonjour(type: "_forge._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { results, _ in
            Task { @MainActor [weak self] in
                self?.refresh(from: results)
            }
        }
        b.stateUpdateHandler = { state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready, .setup:
                    self.isBrowsing = true
                case .cancelled, .failed:
                    self.isBrowsing = false
                default:
                    break
                }
            }
        }
        b.start(queue: .main)
        browser = b

        // Gen2: avahi 표준 `_ssh._tcp` 광고 — 서비스명이 곧 호스트네임(darwin-m2).
        let sshParams = NWParameters()
        sshParams.includePeerToPeer = true
        let sb = NWBrowser(
            for: .bonjour(type: "_ssh._tcp", domain: nil), using: sshParams)
        sb.browseResultsChangedHandler = { results, _ in
            Task { @MainActor [weak self] in
                self?.refreshSSH(from: results)
            }
        }
        sb.start(queue: .main)
        sshBrowser = sb
        isBrowsing = true
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        sshBrowser?.cancel()
        sshBrowser = nil
        isBrowsing = false
        discovered.removeAll()
        discoveredSSH.removeAll()
    }

    deinit {
        browser?.cancel()
        sshBrowser?.cancel()
    }

    /// `_ssh._tcp` 발견 중 특정 프로파일의 로봇만 (mDNS 이름 prefix 매칭, FR-2).
    public func discoveredRobots(for profile: RobotProfile) -> [Discovered] {
        discoveredSSH.filter { RobotProfile.matching(bonjourServiceName: $0.serviceName)?.id == profile.id }
    }

    public func endpoint(for service: Discovered) -> Endpoint {
        .network(host: service.host, port: service.port)
    }

    // MARK: - Internal

    private func refresh(from results: Set<NWBrowser.Result>) {
        var found: [Discovered] = []
        for r in results {
            guard case .service(let name, _, _, _) = r.endpoint else { continue }
            // mDNS 표준: <serviceName>.local 가 호스트네임으로 resolve.
            // 포트는 Bonjour TXT record에서 받을 수도 있으나, 현재 구현은 forge serve의
            // default port (5530)을 가정. 추후 NWConnection으로 actual host/port resolve.
            let host = name.lowercased() + ".local"
            found.append(Discovered(
                id: name,
                serviceName: name,
                host: host,
                port: 5530
            ))
        }
        // 안정 정렬 — 같은 검색 결과면 같은 순서.
        discovered = found.sorted(by: { $0.serviceName < $1.serviceName })
    }

    private func refreshSSH(from results: Set<NWBrowser.Result>) {
        var found: [Discovered] = []
        for r in results {
            guard case .service(let name, _, _, _) = r.endpoint else { continue }
            // avahi 의 `_ssh._tcp` 서비스명은 호스트네임 — `<name>.local:22` 로 접속.
            found.append(Discovered(
                id: "ssh:\(name)",
                serviceName: name,
                host: name.lowercased() + ".local",
                port: DFConnectionConstants.sshPort
            ))
        }
        discoveredSSH = found.sorted(by: { $0.serviceName < $1.serviceName })
    }
}
