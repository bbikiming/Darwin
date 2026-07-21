import Foundation

/// **mDNS 호스트 → IPv4 해석 (2026-07-21, Gen2 FR-2)**.
///
/// `darwin-m2.local` 같은 mDNS 이름은 SSH 는 그대로 붙지만, 하류 소비자
/// (`ConnectionLinkKind` 유무선 분류, UDP 텔레메트리 업링크의 Mac IP /24 매칭,
/// E-STOP UDP 타깃)는 IPv4 를 요구한다. 연결 직전에 한 번 해석해 IP 를 넘긴다.
/// 해석 실패 시 원래 이름을 그대로 쓴다 (SSH 는 mDNSResponder 로 자체 해석 가능).
public enum HostResolver {

    /// 엄격 IPv4 판정 (4옥텟 0-255).
    public static func isIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { p in
            !p.isEmpty && p.allSatisfy(\.isNumber) && (0...255).contains(Int(p) ?? -1)
        }
    }

    /// 호스트명을 IPv4 문자열로 해석. 이미 IPv4 면 그대로. 실패 시 nil.
    /// getaddrinfo 는 블로킹 — 백그라운드 큐에서 수행한다 (mDNS 미해석 시 수 초 소요 가능).
    public static func resolveIPv4(_ host: String) async -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if isIPv4(trimmed) { return trimmed }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo(
                    ai_flags: 0,
                    ai_family: AF_INET,
                    ai_socktype: SOCK_STREAM,
                    ai_protocol: 0,
                    ai_addrlen: 0,
                    ai_canonname: nil,
                    ai_addr: nil,
                    ai_next: nil
                )
                var res: UnsafeMutablePointer<addrinfo>?
                let rc = getaddrinfo(trimmed, nil, &hints, &res)
                defer { if let res { freeaddrinfo(res) } }
                guard rc == 0, let first = res, let sa = first.pointee.ai_addr,
                      first.pointee.ai_family == AF_INET
                else {
                    cont.resume(returning: nil)
                    return
                }
                var ipv4 = sockaddr_in()
                memcpy(&ipv4, sa, min(Int(first.pointee.ai_addrlen),
                                      MemoryLayout<sockaddr_in>.size))
                var addr = ipv4.sin_addr
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: String(cString: buf))
            }
        }
    }
}
