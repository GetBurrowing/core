import XCTest

@testable import App

/// BurrowNativePlugin.copyText (task 01a22883): the agent terminal's link
/// that the program copied (OSC 52) goes to the system pasteboard. The web
/// side is apps/platform/assets/js/terminal/native_copy.js; the scan below
/// reads it from the checkout, so a rename on either side fails.
final class TerminalCopyTextTests: XCTestCase {
    private static let root: URL = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url
    }()

    func testWritesOnlyWhileActiveAndOnlyNonEmptyTextWithinTheLimit() {
        var written: [String] = []
        let write: (String) -> Void = { written.append($0) }
        let link = "https://claude.com/cai/oauth/authorize?state=" + String(repeating: "A", count: 420)

        XCTAssertTrue(BurrowNativePlugin.copy(link, active: true, write: write))
        XCTAssertEqual(written, [link])

        XCTAssertFalse(BurrowNativePlugin.copy(link, active: false, write: write))
        XCTAssertFalse(BurrowNativePlugin.copy(nil, active: true, write: write))
        XCTAssertFalse(BurrowNativePlugin.copy("", active: true, write: write))
        let atLimit = String(repeating: "A", count: BurrowNativePlugin.copyTextLimit)
        XCTAssertTrue(BurrowNativePlugin.copy(atLimit, active: true, write: write))
        XCTAssertFalse(BurrowNativePlugin.copy(atLimit + "A", active: true, write: write))
        XCTAssertEqual(written.count, 2)
    }

    func testMethodIsRegisteredAndIsTheOneTheWebCalls() throws {
        XCTAssertTrue(BurrowNativePlugin().pluginMethods.contains { $0.name == "copyText" })
        XCTAssertEqual(NSStringFromSelector(#selector(BurrowNativePlugin.copyText(_:))), "copyText:")
        let js = try String(
            contentsOf: Self.root.appendingPathComponent("apps/platform/assets/js/terminal/native_copy.js"), encoding: .utf8)
        XCTAssertTrue(js.contains("plugin.copyText({ text })"))
        XCTAssertTrue(js.contains("typeof plugin.copyText !== \"function\""))
        XCTAssertTrue(js.contains("reply?.copied === true"))
    }
}
