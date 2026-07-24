import XCTest
@testable import MobilePilotKit

// MARK: - SPEC-P3 §6 그룹 5: MJPEG 파서

final class MJPEGParserTests: XCTestCase {

    // MARK: - 헬퍼

    /// 합성 multipart 스트림 생성.
    private func makeMultipart(boundary: String, jpegs: [Data]) -> Data {
        var result = Data()
        let crlf = "\r\n"
        for jpeg in jpegs {
            var part = "--\(boundary)\(crlf)"
            part += "Content-Type: image/jpeg\(crlf)"
            part += "Content-Length: \(jpeg.count)\(crlf)"
            part += "\(crlf)"
            result.append(Data(part.utf8))
            result.append(jpeg)
            result.append(Data(crlf.utf8))
        }
        result.append(Data("--\(boundary)\(crlf)".utf8))
        return result
    }

    /// 가짜 JPEG 데이터 (SOI + content + EOI).
    private func fakeJPEG(_ id: UInt8) -> Data {
        Data([0xFF, 0xD8, id, 0xFF, 0xD9])
    }

    // MARK: - 기본 프레임 분리

    func test_two_frames_extracted() {
        var frames: [Data] = []
        let parser = MJPEGParser(boundary: "frame") { data in
            frames.append(data)
        }

        let jpeg1 = fakeJPEG(1)
        let jpeg2 = fakeJPEG(2)
        let stream = makeMultipart(boundary: "frame", jpegs: [jpeg1, jpeg2])
        parser.appendData(stream)

        XCTAssertEqual(frames.count, 2, "2개 프레임 분리")
        XCTAssertEqual(frames[0], jpeg1, "첫 번째 JPEG")
        XCTAssertEqual(frames[1], jpeg2, "두 번째 JPEG")
    }

    func test_three_frames_extracted() {
        var frames: [Data] = []
        let parser = MJPEGParser(boundary: "mjpeg") { frames.append($0) }

        let jpegs = (1...3).map { fakeJPEG(UInt8($0)) }
        let stream = makeMultipart(boundary: "mjpeg", jpegs: jpegs)
        parser.appendData(stream)

        XCTAssertEqual(frames.count, 3, "3개 프레임 분리")
    }

    // MARK: - 청크 분할 수신 (스트리밍 시뮬레이션)

    func test_chunked_delivery_assembles_frames() {
        var frames: [Data] = []
        let parser = MJPEGParser(boundary: "frame") { frames.append($0) }

        let jpeg = fakeJPEG(99)
        let stream = makeMultipart(boundary: "frame", jpegs: [jpeg])

        // 1바이트씩 분할 전송
        for i in 0..<stream.count {
            parser.appendData(Data([stream[i]]))
        }

        XCTAssertEqual(frames.count, 1, "청크 분할 후 1 프레임")
        XCTAssertEqual(frames[0], jpeg, "JPEG 무결성")
    }

    // MARK: - 미완성 스트림 (경계 미수신)

    func test_incomplete_stream_yields_no_frames() {
        var frames: [Data] = []
        let parser = MJPEGParser(boundary: "frame") { frames.append($0) }

        // 두 번째 경계 없이 전송 (JPEG SOI+EOI 바이트)
        var partial = Data("--frame\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        partial.append(contentsOf: [0xFF, 0xD8, 0xFF, 0xD9])
        parser.appendData(partial)

        XCTAssertEqual(frames.count, 0, "미완성 스트림 = 프레임 없음")
    }

    // MARK: - 빈 JPEG 바디

    func test_empty_body_not_emitted() {
        var frames: [Data] = []
        let parser = MJPEGParser(boundary: "b") { frames.append($0) }

        // 헤더만 있고 바디 없는 파트
        let stream = Data("--b\r\nContent-Type: image/jpeg\r\n\r\n\r\n--b\r\n".utf8)
        parser.appendData(stream)
        XCTAssertEqual(frames.count, 0, "빈 바디 미방출")
    }
}
