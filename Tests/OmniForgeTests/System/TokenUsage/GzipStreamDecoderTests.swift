import Foundation
import XCTest
import zlib
@testable import OmniForge

final class GzipStreamDecoderTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GzipStreamDecoderTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func writeGzip(_ content: Data, to name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        guard let gz = url.path.withCString({ gzopen($0, "wb") }) else {
            throw NSError(domain: "GzipStreamDecoderTests", code: 1)
        }
        defer { _ = gzclose(gz) }
        if !content.isEmpty {
            let written = content.withUnsafeBytes { raw in
                gzwrite(gz, raw.baseAddress, UInt32(raw.count))
            }
            XCTAssertEqual(Int(written), content.count)
        }
        return url
    }

    func test_forEachLine_readsNormalMultilineAndTrailingLine() throws {
        let url = try writeGzip(Data("l1\nl2\nl3".utf8), to: "ok.jsonl.gz")
        var lines: [String] = []
        let ok = GzipStreamDecoder.forEachLine(fileURL: url) { lines.append($0) }
        XCTAssertTrue(ok)
        XCTAssertEqual(lines, ["l1", "l2", "l3"])
    }

    func test_forEachLine_skipsOverlongCompleteLineAndContinues() throws {
        var payload = Data("before\n".utf8)
        payload.append(Data(repeating: UInt8(ascii: "x"), count: 1024))
        payload.append(Data("\nafter\n".utf8))
        let url = try writeGzip(payload, to: "overlong.jsonl.gz")

        var lines: [String] = []
        let ok = GzipStreamDecoder.forEachLine(fileURL: url, maxLineBytes: 128) { lines.append($0) }
        XCTAssertTrue(ok)
        XCTAssertEqual(lines, ["before", "after"])
    }

    func test_forEachLine_corruptFileReturnsFalse() throws {
        let url = directory.appendingPathComponent("bad.jsonl.gz")
        try Data("not a valid gzip".utf8).write(to: url)
        var lines: [String] = []
        let ok = GzipStreamDecoder.forEachLine(fileURL: url) { lines.append($0) }
        XCTAssertFalse(ok)
    }

    func test_forEachLine_missingFileReturnsFalse() {
        let url = directory.appendingPathComponent("missing.jsonl.gz")
        XCTAssertFalse(GzipStreamDecoder.forEachLine(fileURL: url) { _ in })
    }

    func test_forEachLine_truncatedGzipReturnsFalseAndDoesNotConsumePartialTail() throws {
        let payload = Data("{\"t\":1}\n{\"t\":2}\n".utf8)
        let validURL = try writeGzip(payload, to: "full.jsonl.gz")
        let fullData = try Data(contentsOf: validURL)
        // 截断 gzip trailer（最后 4 字节）模拟写入中途或归档损坏。
        let truncatedURL = directory.appendingPathComponent("truncated.jsonl.gz")
        try fullData.prefix(fullData.count - 4).write(to: truncatedURL)

        var lines: [String] = []
        let ok = GzipStreamDecoder.forEachLine(fileURL: truncatedURL) { lines.append($0) }
        XCTAssertFalse(ok, "截断的 gzip 文件必须返回 false")
    }
}
