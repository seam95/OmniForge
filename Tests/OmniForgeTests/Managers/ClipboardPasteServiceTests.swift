import AppKit
import XCTest
@testable import OmniForge

/// 粘贴服务：写入剪贴板 → 关闭面板 → 权限预检 → 焦点交还（有原应用时，确认后同栈注入）。
final class ClipboardPasteServiceTests: XCTestCase {
    func test_unloadedPayloadDoesNotClearCloseOrPostPaste() {
        let writer = FakePasteboardWriter()
        let poster = FakeKeyEventPoster()
        let service = makeService(writer: writer, poster: poster)
        let entry = ClipboardEntry(
            id: UUID(),
            createdAt: Date(),
            type: .text,
            preview: "missing",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text(nil)
        )
        var didClose = false

        service.paste(entry: entry, close: { didClose = true })

        XCTAssertEqual(writer.clearCount, 0)
        XCTAssertFalse(didClose)
        XCTAssertEqual(poster.postCount, 0)
    }

    func test_pasteWritesTextAndPostsCommandVSynchronously() {
        let writer = FakePasteboardWriter()
        let poster = FakeKeyEventPoster()
        let service = makeService(writer: writer, poster: poster)

        let written = service.paste(entry: makeTextEntry(), close: nil)

        XCTAssertTrue(written, "已写入剪贴板时返回 true：调用方据此判定「这次变化是本应用自己写的」")
        XCTAssertEqual(writer.clearCount, 1)
        XCTAssertEqual(writer.lastString, "Hello")
        XCTAssertEqual(poster.postCount, 1)
    }

    func test_unloadedPayloadReportsNotWritten() {
        let service = makeService(poster: FakeKeyEventPoster())
        let entry = ClipboardEntry(
            id: UUID(),
            createdAt: Date(),
            type: .image,
            preview: "missing",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .image(nil)
        )

        XCTAssertFalse(service.paste(entry: entry, close: nil), "内容未加载时未写入剪贴板")
    }

    func test_pasteCallsCloseBeforePosting() {
        let poster = FakeKeyEventPoster()
        let service = makeService(poster: poster)

        var events: [String] = []
        poster.onPost = { events.append("post") }

        service.paste(entry: makeTextEntry(), close: { events.append("close") })

        XCTAssertEqual(events, ["close", "post"])
    }

    func test_pasteWithReactivatePostsWhenHandoffConfirms() {
        let poster = FakeKeyEventPoster()
        let service = makeService(poster: poster)

        var events: [String] = []
        poster.onPost = { events.append("post") }

        service.paste(
            entry: makeTextEntry(),
            close: { events.append("close") },
            reactivate: {
                events.append("reactivate")
                return true
            }
        )

        // 关面板 → 焦点交还确认 → 同一调用栈注入
        XCTAssertEqual(events, ["close", "reactivate", "post"])
    }

    func test_pasteWithReactivateSkipsPostWhenFocusStillSelf() {
        let poster = FakeKeyEventPoster()
        let service = makeService(poster: poster)

        service.paste(
            entry: makeTextEntry(),
            close: nil,
            reactivate: { false }
        )

        // 焦点确认滞留本 app（便签）时跳过注入：错投比不粘更糟（剪贴板已写入可手动粘贴）
        XCTAssertEqual(poster.postCount, 0)
    }

    func test_pasteWithReactivateSkipsHandoffWhenAccessibilityMissing() {
        let poster = FakeKeyEventPoster()
        var deniedPromptCount = 0
        let service = ClipboardPasteService(
            writer: FakePasteboardWriter(),
            keyPoster: poster,
            isAccessibilityGranted: { false },
            onAccessibilityDenied: { deniedPromptCount += 1 }
        )
        var handoffCount = 0

        service.paste(
            entry: makeTextEntry(),
            close: nil,
            reactivate: {
                handoffCount += 1
                return true
            }
        )

        // 权限缺失时仅引导授权：不交还焦点、不注入（内容已写入剪贴板可手动粘贴）
        XCTAssertEqual(handoffCount, 0)
        XCTAssertEqual(poster.postCount, 0)
        XCTAssertEqual(deniedPromptCount, 1)
    }

    func test_pasteWithoutAccessibilityWritesPasteboardButDoesNotPost() {
        let writer = FakePasteboardWriter()
        let poster = FakeKeyEventPoster()
        var deniedPromptCount = 0
        let service = ClipboardPasteService(
            writer: writer,
            keyPoster: poster,
            isAccessibilityGranted: { false },
            onAccessibilityDenied: { deniedPromptCount += 1 }
        )

        service.paste(entry: makeTextEntry(), close: nil)

        // 权限缺失时合成按键会静默失效：内容仍写入（可手动 Cmd+V 补救），改为触发授权引导。
        XCTAssertEqual(writer.clearCount, 1)
        XCTAssertEqual(writer.lastString, "Hello")
        XCTAssertEqual(poster.postCount, 0)
        XCTAssertEqual(deniedPromptCount, 1)
    }

    func test_pasteDoesNotPromptWhenAccessibilityGranted() {
        let poster = FakeKeyEventPoster()
        var deniedPromptCount = 0
        let service = ClipboardPasteService(
            keyPoster: poster,
            isAccessibilityGranted: { true },
            onAccessibilityDenied: { deniedPromptCount += 1 }
        )

        service.paste(entry: makeTextEntry(), close: nil)

        XCTAssertEqual(poster.postCount, 1)
        XCTAssertEqual(deniedPromptCount, 0)
    }

    func test_pasteWithoutAccessibilityReportsWritten() {
        let writer = FakePasteboardWriter()
        let service = ClipboardPasteService(
            writer: writer,
            keyPoster: FakeKeyEventPoster(),
            isAccessibilityGranted: { false }
        )

        // 只写不粘也是写入了剪贴板：调用方仍需把它当作「自己写的」，否则历史会记下这次粘贴。
        XCTAssertTrue(service.paste(entry: makeTextEntry(), close: nil))
        XCTAssertEqual(writer.lastString, "Hello")
    }

    func test_pasteWritesURLAsSingleItemWithPlainTextAndURLFormats() throws {
        let writer = FakePasteboardWriter()
        let poster = FakeKeyEventPoster()
        let service = makeService(writer: writer, poster: poster)

        service.paste(entry: makeURLEntry(), close: nil)

        XCTAssertEqual(writer.stringByType.count, 0, "不得先 setString 再 writeObjects 产生两个剪贴板项")
        XCTAssertEqual(writer.writeObjectsCallCount, 1)
        XCTAssertEqual(writer.lastWrittenObjects.count, 1)
        let item = try XCTUnwrap(writer.lastWrittenObjects.first as? NSPasteboardItem)
        XCTAssertEqual(item.string(forType: .string), "https://example.com/docs?q=inputlock")
        XCTAssertEqual(item.string(forType: .URL), "https://example.com/docs?q=inputlock")
        XCTAssertEqual(poster.postCount, 1)
    }

    func test_systemPasteboardWriter_writesURLAsSinglePasteboardItem() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("omniforge.paste.url.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        let writer = SystemPasteboardWriter(pasteboard: pasteboard)
        let poster = FakeKeyEventPoster()
        let service = ClipboardPasteService(
            writer: writer,
            keyPoster: poster,
            isAccessibilityGranted: { true }
        )

        service.paste(entry: makeURLEntry(), close: nil)

        XCTAssertEqual(pasteboard.pasteboardItems?.count, 1, "系统剪贴板只应包含单个条目，避免重复粘贴")
        XCTAssertEqual(pasteboard.string(forType: .string), "https://example.com/docs?q=inputlock")
        XCTAssertEqual(pasteboard.string(forType: .URL), "https://example.com/docs?q=inputlock")
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]
        XCTAssertEqual(urls?.map(\.absoluteString), ["https://example.com/docs?q=inputlock"])
    }

    func test_pasteWritesRTFWithPlainTextFallbackAsSingleItem() throws {
        let attributed = NSAttributedString(string: "Formatted Hello")
        let rtfData = try attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        let entry = ClipboardEntry(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            createdAt: Date(timeIntervalSince1970: 1_700_000_200),
            type: .rtf,
            preview: "Formatted Hello",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .rtf(rtfData)
        )

        let writer = FakePasteboardWriter()
        let poster = FakeKeyEventPoster()
        let service = makeService(writer: writer, poster: poster)

        service.paste(entry: entry, close: nil)

        XCTAssertEqual(writer.writeObjectsCallCount, 1)
        XCTAssertEqual(writer.lastWrittenObjects.count, 1)
        let item = try XCTUnwrap(writer.lastWrittenObjects.first as? NSPasteboardItem)
        XCTAssertEqual(item.data(forType: .rtf), rtfData)
        XCTAssertEqual(item.string(forType: .string), "Formatted Hello")
        XCTAssertEqual(poster.postCount, 1)

        // 真实系统剪贴板往返验证
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("omniforge.paste.rtf.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let systemService = ClipboardPasteService(
            writer: SystemPasteboardWriter(pasteboard: pasteboard),
            keyPoster: FakeKeyEventPoster(),
            isAccessibilityGranted: { true }
        )
        systemService.paste(entry: entry, close: nil)

        XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
        XCTAssertEqual(pasteboard.string(forType: .string), "Formatted Hello")
        XCTAssertEqual(pasteboard.data(forType: .rtf), rtfData)
    }

    private func makeService(
        writer: FakePasteboardWriter = FakePasteboardWriter(),
        poster: FakeKeyEventPoster
    ) -> ClipboardPasteService {
        ClipboardPasteService(
            writer: writer,
            keyPoster: poster,
            isAccessibilityGranted: { true }
        )
    }
}

private func makeTextEntry() -> ClipboardEntry {
    ClipboardEntry(
        id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        type: .text,
        preview: "Hello",
        sourceAppBundleID: nil,
        sourceAppName: nil,
        content: .text("Hello")
    )
}

private func makeURLEntry() -> ClipboardEntry {
    ClipboardEntry(
        id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
        createdAt: Date(timeIntervalSince1970: 1_700_000_100),
        type: .url,
        preview: "https://example.com/docs?q=inputlock",
        sourceAppBundleID: nil,
        sourceAppName: nil,
        content: .url(URL(string: "https://example.com/docs?q=inputlock")!)
    )
}

private final class FakePasteboardWriter: PasteboardWriting {
    private(set) var clearCount = 0
    private(set) var lastString: String?
    private(set) var stringByType: [NSPasteboard.PasteboardType: String] = [:]
    private(set) var writeObjectsCallCount = 0
    private(set) var lastWrittenObjects: [NSPasteboardWriting] = []

    func clearContents() {
        clearCount += 1
    }

    @discardableResult
    func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool {
        lastString = string
        stringByType[type] = string
        return true
    }

    @discardableResult
    func setData(_ data: Data, forType type: NSPasteboard.PasteboardType) -> Bool {
        true
    }

    @discardableResult
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        writeObjectsCallCount += 1
        lastWrittenObjects = objects
        return true
    }
}

private final class FakeKeyEventPoster: KeyEventPosting {
    var onPost: (() -> Void)?
    private(set) var postCount = 0

    func postCommandV() {
        postCount += 1
        onPost?()
    }

    func postCommandC() {}
}
