import AppKit
import ForgeCore
import Foundation

/// ROBOTIS official camera tutorial / demo compatible endpoint.
///
/// Official source pattern:
/// - server: `mjpg_streamer` on TCP 8080
/// - frame: `GET /?action=snapshot&n=<sequence>`
/// - browser demo: repeatedly inserts a new image layer after each `onload`
public struct PilotCameraEndpoint: Equatable, Sendable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16 = 8080) {
        self.host = Self.normalizeHost(host)
        self.port = port
    }

    public var pageURL: URL? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = Int(port)
        components.path = "/"
        return components.url
    }

    public func snapshotURL(sequence: Int) -> URL? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = Int(port)
        components.path = "/"
        components.queryItems = [
            URLQueryItem(name: "action", value: "snapshot"),
            URLQueryItem(name: "n", value: String(sequence))
        ]
        return components.url
    }

    /// mjpg-streamer 표준 stream endpoint — multipart/x-mixed-replace 실시간 MJPEG.
    /// 종전 snapshot 폴링 (4 fps) 대비 30 fps 급 실시간 재생.
    public var streamURL: URL? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = Int(port)
        components.path = "/"
        components.queryItems = [
            URLQueryItem(name: "action", value: "stream")
        ]
        return components.url
    }

    public var displayName: String {
        "\(host):\(port)"
    }

    /// 2026-05-17 A8 fix: IPv6 정식 지원 추가. 처리 가능 입력:
    /// - `http://192.168.123.1` / `https://...` (scheme-ful URL)
    /// - `http://[::1]:8080` (bracketed IPv6 + port)
    /// - `[::1]:8080` (scheme-less bracketed IPv6 + port)
    /// - `[::1]` (bracketed IPv6 only)
    /// - `192.168.123.1:8080` / `192.168.123.1` (IPv4)
    /// - `192.168.123.1/path` (path strip)
    /// - `2001:db8::1` (bare IPv6 with multiple `:` — heuristic: 2+ colons & no `]` ⇒ IPv6, port 분리 안 함)
    private static func normalizeHost(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return DFConnectionConstants.robotEthernetIP }

        // scheme-ful URL — URL.host 가 IPv6 / IPv4 / hostname 자동 추출.
        if let url = URL(string: value),
           let host = url.host,
           url.scheme == "http" || url.scheme == "https" {
            return host
        }

        // bracketed IPv6 — `[...]` 안 내용 추출.
        if value.hasPrefix("[") {
            if let closing = value.firstIndex(of: "]") {
                let inner = String(value[value.index(after: value.startIndex)..<closing])
                return inner.isEmpty ? DFConnectionConstants.robotEthernetIP : inner
            }
        }

        // path strip — '/' 이후 제거 (단 `[::1]/path` 는 위에서 처리됨).
        if let slash = value.firstIndex(of: "/") {
            value = String(value[..<slash])
        }

        // bare IPv6 (2+ colons, no brackets) — port 분리 안 함, 전체 host.
        let colonCount = value.filter({ $0 == ":" }).count
        if colonCount >= 2 {
            return value
        }

        // 단일 `:` — IPv4:port → host 추출.
        if colonCount == 1, let colon = value.lastIndex(of: ":") {
            value = String(value[..<colon])
        }
        return value.isEmpty ? DFConnectionConstants.robotEthernetIP : value
    }
}

/// 카메라 endpoint 실패 사유 — Sprint 17 UX 권고 (2026-05-13).
///
/// `Phase.failed(String)` 의 raw localizedDescription 은 사용자에게 의미 없음
/// ("Could not connect to the server.", "The request timed out." 등). 본 enum
/// 으로 URLError 코드 / HTTP status / 디코딩 실패를 카테고리화하여 PilotCameraView
/// 가 "8080 닫힘", "응답 없음", "포트 다름" 같이 행동 가능한 라벨을 보여준다.
public enum CameraFailureReason: Equatable, Sendable {
    /// 포트 8080 이 닫혀 있음 (ECONNREFUSED). camera_tutorial 미실행이 거의 확실.
    case portClosed
    /// 호스트 자체 응답 없음 (timeout / unreachable). 네트워크/IP 문제 가능.
    case hostUnreachable
    /// 응답 시간 초과 (서버 busy / 카메라 응답 지연).
    case timeout
    /// HTTP 응답이 200..<300 이 아닌 경우.
    case httpStatus(Int)
    /// JPEG 디코딩 실패 — endpoint 가 mjpg-streamer 가 아닐 가능성.
    case decodeFailed
    /// URL 생성 실패 (호스트 형식 오류 등).
    case invalidURL
    /// 그 외 (기타 URLError / 시스템 오류). localizedDescription 보존.
    case other(String)

    /// 사용자에게 보여줄 짧은 라벨 — chip / subtitle 용 (8자 이내 권장).
    public var shortLabel: String {
        switch self {
        case .portClosed:        return "포트 닫힘"
        case .hostUnreachable:   return "응답 없음"
        case .timeout:           return "타임아웃"
        case .httpStatus(let c): return "HTTP \(c)"
        case .decodeFailed:      return "디코딩 실패"
        case .invalidURL:        return "URL 오류"
        case .other:             return "연결 끊김"
        }
    }

    /// 사용자에게 보여줄 상세 설명 — placeholder / panel subtitle 용.
    public var detailMessage: String {
        switch self {
        case .portClosed:
            return "8080 포트가 닫혀 있어요. 로봇에서 카메라 데모를 시작해 주세요."
        case .hostUnreachable:
            return "로봇 호스트에서 응답이 없어요. 네트워크 또는 IP를 확인해 주세요."
        case .timeout:
            return "카메라 응답이 너무 느려요. 카메라 데모를 재시작해 주세요."
        case .httpStatus(let c):
            return "예상 못한 HTTP 응답 (\(c)). 다른 서비스가 8080을 잡고 있는지 확인해 주세요."
        case .decodeFailed:
            return "JPEG 디코딩 실패. mjpg_streamer 또는 camera_tutorial 가 맞는지 확인해 주세요."
        case .invalidURL:
            return "카메라 주소 형식이 잘못됐어요. 연결 호스트를 확인해 주세요."
        case .other(let raw):
            return "카메라 통신 오류: \(raw)"
        }
    }

    /// 사용자가 다음 어디로 가야 해결되는지 — 단축 버튼 라벨.
    public var suggestedActionLabel: String? {
        switch self {
        case .portClosed, .timeout, .decodeFailed: return "원격 명령으로 가기"
        case .hostUnreachable:                     return "연결 마법사로 가기"
        case .httpStatus, .invalidURL, .other:     return nil
        }
    }

    /// URLError / HTTPURLResponse → 본 카테고리로 분류.
    public static func from(error: any Error) -> CameraFailureReason {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotConnectToHost:
                return .portClosed
            case .timedOut:
                return .timeout
            case .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet,
                 .networkConnectionLost, .resourceUnavailable:
                return .hostUnreachable
            default:
                return .other(urlError.localizedDescription)
            }
        }
        return .other(error.localizedDescription)
    }
}
