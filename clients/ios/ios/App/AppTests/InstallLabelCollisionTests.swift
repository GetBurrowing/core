import XCTest

@testable import App

/// Task 01a23870 (canvas 01a23874 "Naming installs"): two installs never
/// wear the same label. Same-name installs are told apart by the leftmost
/// host label at which they all differ, else the full host; never an
/// ellipsis. Fixture hosts are example.test-style only.
final class InstallLabelCollisionTests: XCTestCase {
    private func names(_ installs: [Install], signedIn: Set<String>? = nil) -> [String] {
        installs.map { InstallLabel.name(for: $0.host, installs: installs, signedIn: signedIn) }
    }

    func testTwoBurrowInstallsGetHostLabels() {
        let installs = [
            Install(host: "app.one.example.test", name: "Burrow"), Install(host: "app.two.example.test", name: "Burrow"),
            Install(host: "lab.example.test", name: "Lab"),
        ]
        XCTAssertEqual(names(installs), ["one", "two", "Lab"])
    }

    func testASharedLeadingLabelIsSkipped() {
        let installs = [Install(host: "burrow.alpha.example.test", name: "Burrow"), Install(host: "burrow.beta.example.test", name: "Burrow")]
        XCTAssertEqual(names(installs), ["alpha", "beta"])
    }

    func testHostsThatDifferOnlyInTheTopLevelDomainUseTheFullHost() {
        let installs = [Install(host: "app.example.test", name: "Burrow"), Install(host: "app.example.invalid", name: "Burrow")]
        XCTAssertEqual(names(installs), ["app.example.test", "app.example.invalid"])
    }

    func testThreeInstallsWithNoUniquePositionUseFullHosts() {
        let installs = [
            Install(host: "app.one.example.test", name: "Burrow"), Install(host: "app.one.example.invalid", name: "Burrow"),
            Install(host: "app.two.example.test", name: "Burrow"),
        ]
        XCTAssertEqual(names(installs), ["app.one.example.test", "app.one.example.invalid", "app.two.example.test"])
    }

    func testUniqueNamesAreUntouchedAndNoLabelHasAnEllipsis() {
        let installs = [Install(host: "app.one.example.test", name: "Alpha"), Install(host: "app.two.example.test", name: "Lab")]
        XCTAssertEqual(names(installs), ["Alpha", "Lab"])
        let colliding = [Install(host: "app.one.example.test", name: "Burrow"), Install(host: "app.two.example.test", name: "Burrow")]
        for label in names(colliding) { XCTAssertFalse(label.contains("…") || label.contains("..."), label) }
    }

    func testTheLabelFlipsBackWhenTheSecondSameNameInstallSignsOut() {
        let installs = [Install(host: "app.one.example.test", name: "Burrow"), Install(host: "app.two.example.test", name: "Burrow")]
        XCTAssertEqual(names(installs, signedIn: ["app.one.example.test", "app.two.example.test"]), ["one", "two"])
        XCTAssertEqual(InstallLabel.name(for: "app.one.example.test", installs: installs, signedIn: ["app.one.example.test"]), "Burrow")
        XCTAssertEqual(
            InstallLabel.label(for: "app.one.example.test", installs: installs, signedIn: ["app.one.example.test", "app.two.example.test"]), "one",
            "the Voice 'on <install>' line reads the same label")
    }

    /// The feed widgets' merge labels same-name installs by host in the
    /// breakdown and on rows.
    func testTheFeedEntryUsesHostLabelsInTheBreakdown() {
        let installs = [Install(host: "app.one.example.test", name: "Burrow"), Install(host: "app.two.example.test", name: "Burrow")]
        let zero = try! JSONDecoder().decode(
            WidgetFeed.self,
            from: Data(
                #"{"as_of":null,"waiting":{"count":0,"rows":[],"counted":["mention","plan","review","sign_off"]},"blocked":{"count":0,"rows":[]},"recent":{"rows":[]},"shipped":{"count":0,"newest_title":null}}"#
                    .utf8))
        let results: [(install: Install, result: InstallResult<CachedWidgetFeed>)] = installs.map {
            (install: $0, result: .ok(CachedWidgetFeed(feed: zero, fetchedAt: Date())))
        }
        let entry = FeedEntry.merged(date: Date(), results: results, saved: installs, scope: .all)
        XCTAssertEqual(entry.waitingSummary.breakdown, "one 0 · two 0")
        XCTAssertTrue(entry.waitingSummary.nothingWaiting)
    }
}
