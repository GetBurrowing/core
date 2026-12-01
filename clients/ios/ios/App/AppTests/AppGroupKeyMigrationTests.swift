import XCTest

@testable import App

/// Task 01a21e75 plan v2 stage 2: values a build-23 app wrote under the old
/// `suite.*` App Group keys reach the renamed `burrow.*` keys, once. Fixture
/// hosts are example.test.
final class AppGroupKeyMigrationTests: XCTestCase {
    private let host = "app.example.test"
    private var defaultsName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaultsName = "migration-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsName)
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: defaultsName)
        super.tearDown()
    }

    private var feed: CachedWidgetFeed {
        CachedWidgetFeed(
            feed: WidgetFeed(
                asOf: nil, waiting: .init(count: 2, rows: []), blocked: .init(count: 1, rows: []), recent: .init(rows: []),
                shipped: .init(count: 0, newestTitle: nil)),
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    /// The build-23 bytes of `feed`, stored under the build-23 key.
    private func writeBuild23Feed() {
        let cache = WidgetFeedCache(defaults: defaults)
        cache.write(feed, for: host)
        let bytes = defaults.data(forKey: "burrow.widgetfeed.v1.\(host)")
        cache.remove(for: host)
        defaults.set(bytes, forKey: "suite.widgetfeed.v1.\(host)")
    }

    /// The reproduction: a feed the build-23 app cached is invisible to the
    /// renamed cache until the migration runs.
    func testAFeedCachedByBuild23IsReadableAfterTheMigration() {
        writeBuild23Feed()
        let cache = WidgetFeedCache(defaults: defaults)
        XCTAssertNil(cache.feed(for: host), "precondition: the renamed cache cannot see the old key")

        XCTAssertEqual(AppGroupKeyMigration.run(defaults: defaults), 1)

        XCTAssertEqual(cache.feed(for: host), feed, "the old feed is readable under the new key")
        XCTAssertNil(defaults.object(forKey: "suite.widgetfeed.v1.\(host)"), "the old key is removed")
        XCTAssertTrue(defaults.bool(forKey: AppGroupKeyMigration.flagKey))
    }

    func testEachOldVoiceValueMoves() {
        let partner = Data(#"{"host":"app.example.test","agent_id":"g1"}"#.utf8)
        defaults.set(partner, forKey: "suite.voice.partner.v1")
        defaults.set(1_800_000_000.0, forKey: "suite.voice.autostart.v1")
        defaults.set(true, forKey: "suite.voice.listening.v1")

        XCTAssertEqual(AppGroupKeyMigration.run(defaults: defaults), 3)

        XCTAssertEqual(defaults.data(forKey: "burrow.voice.partner.v1"), partner)
        XCTAssertEqual(defaults.double(forKey: "burrow.voice.autostart.v1"), 1_800_000_000.0)
        XCTAssertEqual(defaults.object(forKey: "burrow.voice.listening.v1") as? Bool, true)
        for old in ["suite.voice.partner.v1", "suite.voice.autostart.v1", "suite.voice.listening.v1"] {
            XCTAssertNil(defaults.object(forKey: old), old)
        }
    }

    func testAnExistingNewValueWins() {
        defaults.set(Data("old".utf8), forKey: "suite.voice.partner.v1")
        defaults.set(Data("new".utf8), forKey: "burrow.voice.partner.v1")
        writeBuild23Feed()
        let newer = CachedWidgetFeed(feed: feed.feed, fetchedAt: Date(timeIntervalSince1970: 1_900_000_000))
        WidgetFeedCache(defaults: defaults).write(newer, for: host)

        XCTAssertEqual(AppGroupKeyMigration.run(defaults: defaults), 0)

        XCTAssertEqual(defaults.data(forKey: "burrow.voice.partner.v1"), Data("new".utf8))
        XCTAssertEqual(WidgetFeedCache(defaults: defaults).feed(for: host), newer)
        XCTAssertNil(defaults.object(forKey: "suite.voice.partner.v1"), "the shadowed old value is still cleared")
        XCTAssertNil(defaults.object(forKey: "suite.widgetfeed.v1.\(host)"))
    }

    func testASecondRunIsANoOp() {
        defaults.set(Data("a".utf8), forKey: "suite.voice.partner.v1")
        XCTAssertEqual(AppGroupKeyMigration.run(defaults: defaults), 1)

        // Anything under an old key after the first run is left alone.
        defaults.set(Data("b".utf8), forKey: "suite.voice.partner.v1")
        XCTAssertEqual(AppGroupKeyMigration.run(defaults: defaults), 0)
        XCTAssertEqual(defaults.data(forKey: "suite.voice.partner.v1"), Data("b".utf8))
        XCTAssertEqual(defaults.data(forKey: "burrow.voice.partner.v1"), Data("a".utf8))
    }

    func testTheKeysThatWereNeverRenamedAreUntouched() {
        let installs = Data(#"[{"host":"app.example.test"}]"#.utf8)
        let counts = Data(#"{"approvals":1}"#.utf8)
        defaults.set(installs, forKey: "suite.installs.v1")
        defaults.set(counts, forKey: "suite.counts.v1.\(host)")
        defaults.set(Data("u".utf8), forKey: "suite.unread.v1.\(host)")
        writeBuild23Feed()

        AppGroupKeyMigration.run(defaults: defaults)

        XCTAssertEqual(defaults.data(forKey: "suite.installs.v1"), installs)
        XCTAssertEqual(defaults.data(forKey: "suite.counts.v1.\(host)"), counts)
        XCTAssertEqual(defaults.data(forKey: "suite.unread.v1.\(host)"), Data("u".utf8))
        XCTAssertNil(defaults.object(forKey: "burrow.installs.v1"))
        XCTAssertNil(defaults.object(forKey: "burrow.counts.v1.\(host)"))
    }
}
