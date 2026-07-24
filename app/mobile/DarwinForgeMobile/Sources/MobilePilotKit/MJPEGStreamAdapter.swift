import Foundation

// MARK: - MJPEG 스트리밍 수신 어댑터 (SPEC-P3 §4)
//
// 비유: 라디오 수신기처럼 — 연속 전파(HTTP chunked body)에서 각 곡(JPEG 프레임)의
// 경계를 탐지해 프레임 핸들러로 넘긴다.
//
// URLSession DataTask 기반 스트리밍 수신 + MJPEGParser 결합.
// WKWebView 금지 — 오버레이 합성을 위해 순수 Data 파이프라인 사용.

/// URLSession 기반 MJPEG 스트림 수신 어댑터.
/// `start(url:)` 호출 후 프레임마다 `onFrame` 콜백을 호출한다.
/// `cam.healthy` 판단을 위해 마지막 프레임 수신 시각도 기록한다.
public final class MJPEGStreamAdapter: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    public typealias FrameCallback = @Sendable (Data) -> Void

    // MARK: - 설정

    private let onFrame: FrameCallback
    private let lock = NSLock()

    // MARK: - 상태

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var parser: MJPEGParser?
    private var _lastFrameDate: Date?

    /// 마지막 JPEG 프레임 수신 시각. cam.healthy 판정에 사용.
    public var lastFrameDate: Date? {
        lock.lock(); defer { lock.unlock() }
        return _lastFrameDate
    }

    /// 마지막 수신된 JPEG 데이터 (UI 표시용).
    private var _lastFrame: Data?
    public var lastFrame: Data? {
        lock.lock(); defer { lock.unlock() }
        return _lastFrame
    }

    // MARK: - Init

    public init(onFrame: @escaping FrameCallback) {
        self.onFrame = onFrame
    }

    // MARK: - 시작/중지

    /// MJPEG 스트림 수신 시작.
    /// - Parameter boundary: Content-Type 의 boundary 파라미터 값.
    ///   nil 이면 기본 `"frame"` 사용.
    public func start(url: URL, boundary: String = "frame") {
        stop()

        let callback = onFrame
        let adapter = self
        let p = MJPEGParser(boundary: boundary) { [weak adapter] jpeg in
            adapter?.lock.lock()
            adapter?._lastFrameDate = Date()
            adapter?._lastFrame = jpeg
            adapter?.lock.unlock()
            callback(jpeg)
        }
        lock.lock(); parser = p; lock.unlock()

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let t = s.dataTask(with: url)
        lock.lock(); session = s; task = t; lock.unlock()
        t.resume()
    }

    /// 스트림 수신 중지.
    public func stop() {
        lock.lock()
        let t = task; let s = session
        task = nil; session = nil; parser = nil
        lock.unlock()
        t?.cancel()
        s?.invalidateAndCancel()
    }

    // MARK: - URLSessionDataDelegate

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                           didReceive data: Data) {
        // macOS URLSession parses `multipart/x-mixed-replace` internally:
        // each sub-response triggers `didReceive response:completionHandler:`, and
        // `didReceive data:` is then called with the raw JPEG body (no boundaries).
        // We detect this by checking for the JPEG SOI marker (0xFF 0xD8) and deliver
        // the frame directly, bypassing MJPEGParser.  If the data is NOT a bare JPEG
        // (e.g., the server does not speak multipart natively and sends the raw
        // multipart stream in one chunk), we fall through to the parser as before.
        if data.count >= 2 && data[0] == 0xFF && data[1] == 0xD8 {
            lock.lock()
            _lastFrameDate = Date()
            _lastFrame = data
            lock.unlock()
            onFrame(data)
            return
        }
        lock.lock(); let p = parser; lock.unlock()
        p?.appendData(data)
    }

    /// `multipart/x-mixed-replace` 응답에 대해 URLSession이 각 JPEG 파트를 새 "서브응답"으로
    /// 처리할 때 호출된다. `.allow`를 반환해야 이후 `didReceive data:`가 JPEG 바디로 전달된다.
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                           didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           didCompleteWithError error: Error?) {
        // 스트림 종료 — 에러 무시(재연결은 뷰 레이어 책임).
    }
}

// MARK: - cam.healthy 판정 로직 (SPEC-P3 §4, 순수 함수)

/// cam.healthy 판정 — 순수 함수. 테스트 가능.
///
/// - Parameters:
///   - frameAge: 마지막 JPEG 프레임 수신 후 경과 시간(s). nil이면 미수신.
///   - tel2Age: 마지막 telemetry.tel2 age(ms). nil이면 미수신.
///   - threshold: 비정상 임계 (기본 1.5s).
/// - Returns: true = 정상, false = "영상 끊김" 배지 표시 필요.
public func isCamHealthy(frameAgeSec: Double?, tel2AgeMs: Double?,
                          thresholdSec: Double = 1.5) -> Bool {
    // 둘 다 nil = 아직 연결 안 됨 → 비정상 처리.
    guard frameAgeSec != nil || tel2AgeMs != nil else { return false }
    if let fa = frameAgeSec, fa > thresholdSec { return false }
    if let ta = tel2AgeMs, ta / 1000.0 > thresholdSec { return false }
    return true
}
