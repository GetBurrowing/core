import UIKit
import XCTest

@testable import App

/// Task 01a23377 stage 4: the terminal web-load error offers Retry.
final class WebLoadErrorViewTests: XCTestCase {
    private func find<T: UIView>(_ type: T.Type, id: String, in root: UIView) -> T? {
        if let view = root as? T, view.accessibilityIdentifier == id { return view }
        for sub in root.subviews {
            if let hit = find(type, id: id, in: sub) { return hit }
        }
        return nil
    }

    func testTerminalErrorRendersARetryAction() {
        var retries = 0
        let view = WebLoadErrorView(retry: { retries += 1 })

        let label = find(UILabel.self, id: "web-load-error", in: view)
        XCTAssertEqual(label?.text?.hasPrefix("Unable to load Burrow."), true)
        XCTAssertEqual(label?.text?.contains("reopen"), false)

        guard let button = find(UIButton.self, id: "web-load-retry", in: view) else {
            return XCTFail("no button with accessibilityIdentifier web-load-retry")
        }
        XCTAssertEqual(button.configuration?.title ?? button.title(for: .normal), "Retry")
        button.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(retries, 1)
    }
}
