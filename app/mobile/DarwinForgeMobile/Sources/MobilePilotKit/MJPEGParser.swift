import Foundation

// MARK: - MJPEG 파서 (SPEC-P3 §4)
//
// 비유: 긴 두루마리 편지에서 "--경계선--" 구분자를 기준으로 JPEG 사진을 잘라내는 것처럼,
// multipart/x-mixed-replace 스트림에서 JPEG 프레임을 분리한다.
//
// WKWebView 없이 순수 Data 파싱 — 오버레이 합성 가능한 이미지 피드 제공.
// URLSession 스트리밍 수신기와 조합: Data 청크를 appendData()로 누적하면
// 완성된 JPEG 프레임이 frameHandler 콜백으로 전달된다.

/// MJPEG `multipart/x-mixed-replace` 스트림 파서.
///
/// 스레드 안전: NSLock 보호 — 임의 스레드에서 appendData() 호출 가능.
public final class MJPEGParser: @unchecked Sendable {

    // MARK: - Types

    public typealias FrameHandler = @Sendable (Data) -> Void

    // MARK: - 설정

    private let boundary: String   // "--{boundary}" 형식 (dash 포함)

    // MARK: - 상태

    private let lock = NSLock()
    private var buffer = Data()

    // MARK: - 콜백

    private let frameHandler: FrameHandler

    // MARK: - Init

    /// - Parameters:
    ///   - boundary: Content-Type 헤더의 boundary 파라미터 값 (dash prefix 없이).
    ///               예: `"frame"` → 실제 구분자 `"--frame"`.
    ///   - frameHandler: JPEG 데이터 완성 시 호출 (임의 스레드).
    public init(boundary: String, frameHandler: @escaping FrameHandler) {
        self.boundary = "--\(boundary)"
        self.frameHandler = frameHandler
    }

    // MARK: - 데이터 누적

    /// URLSession 에서 수신한 청크를 누적하고 완성 프레임을 추출.
    public func appendData(_ data: Data) {
        lock.lock()
        buffer.append(data)
        let extracted = extractFrames()
        lock.unlock()
        for frame in extracted {
            frameHandler(frame)
        }
    }

    // MARK: - Private: 프레임 추출 (lock 내부에서 호출)

    private func extractFrames() -> [Data] {
        var frames: [Data] = []
        guard let boundaryData = boundary.data(using: .utf8) else { return [] }

        while true {
            // 첫 번째 경계 위치 탐색.
            guard let firstRange = buffer.range(of: boundaryData) else { break }

            // 첫 경계 이후 두 번째 경계 탐색 — 파트 끝.
            let afterFirst = firstRange.upperBound
            guard let secondRange = buffer.range(of: boundaryData, in: afterFirst..<buffer.endIndex) else {
                break   // 두 번째 경계 아직 미수신 — 대기.
            }

            // 파트 = 첫 경계 이후 ~ 두 번째 경계 이전.
            let partData = buffer[afterFirst..<secondRange.lowerBound]

            // 헤더/바디 분리: "\r\n\r\n" 또는 "\n\n".
            if let jpegData = extractJPEG(from: partData) {
                frames.append(jpegData)
            }

            // 소비된 부분 제거 (두 번째 경계부터 유지).
            buffer = Data(buffer[secondRange.lowerBound...])
        }
        return frames
    }

    /// 헤더 블록을 건너뛰고 JPEG 바이너리 추출.
    private func extractJPEG(from part: Data) -> Data? {
        // CRLF-CRLF 또는 LF-LF 분리자 탐색.
        let separators: [Data] = [
            Data("\r\n\r\n".utf8),
            Data("\n\n".utf8)
        ]
        for sep in separators {
            if let sepRange = part.range(of: sep) {
                let bodyStart = sepRange.upperBound
                guard bodyStart < part.endIndex else { return nil }
                // 후미 CRLF 제거.
                var bodyEnd = part.endIndex
                if bodyEnd >= part.startIndex + 2 {
                    let tail = part[(bodyEnd - 2)...]
                    if tail == Data("\r\n".utf8) { bodyEnd -= 2 }
                }
                let jpeg = Data(part[bodyStart..<bodyEnd])
                return jpeg.isEmpty ? nil : jpeg
            }
        }
        return nil
    }
}

// MARK: - Data range search helper (range(of:in:))

private extension Data {
    func range(of searchData: Data, in range: Range<Data.Index>? = nil) -> Range<Data.Index>? {
        let searchRange = range ?? startIndex..<endIndex
        guard !searchData.isEmpty,
              searchRange.count >= searchData.count else { return nil }

        let searchCount = searchData.count
        let limit = searchRange.upperBound - searchCount + 1

        for i in searchRange.lowerBound..<limit {
            let slice = self[i..<(i + searchCount)]
            if slice.elementsEqual(searchData) {
                return i..<(i + searchCount)
            }
        }
        return nil
    }
}
