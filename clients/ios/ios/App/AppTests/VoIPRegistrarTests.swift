import XCTest

@testable import App

/// VoIP registration across sign-out and over time (task 01a28136). The
/// server drops a host's VoIP row on sign-out and on an APNs 410 without
/// the app learning of it, so the app must post the credential again after
/// `forget(host:)` and once a registration is `reregisterInterval` old,
/// and never twice for one sign-in otherwise.
@MainActor
final class VoIPRegistrarTests: XCTestCase {
    private let host = "install.example"
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var posts: [(hex: String, host: String)] = []
    private var failNext = false
    private lazy var installs = [host]

    private func makeRegistrar() -> VoIPRegistrar {
        let registrar = VoIPRegistrar(
            now: { [unowned self] in self.clock },
            isSignedIn: { _ in true },
            hosts: { [unowned self] in self.installs },
            post: { [unowned self] hex, host in
                self.posts.append((hex, host))
                if self.failNext {
                    self.failNext = false
                    throw URLError(.notConnectedToInternet)
                }
            })
        registrar.hexCredential = "abcd"
        return registrar
    }

    private func register(_ registrar: VoIPRegistrar) async {
        for task in registrar.registerWithSignedInInstalls() { await task.value }
    }

    func testSignOutThenSignInRepostsTheToken() async {
        let registrar = makeRegistrar()
        await register(registrar)
        registrar.forget(host: host)
        await register(registrar)
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts.map(\.host), [host, host])
        XCTAssertEqual(posts.map(\.hex), ["abcd", "abcd"])
    }

    /// Launch and become-active in the same turn: one post.
    func testTwoRegistersWithoutSignOutPostOnce() async {
        let registrar = makeRegistrar()
        let first = registrar.registerWithSignedInInstalls()
        let second = registrar.registerWithSignedInInstalls()
        for task in first + second { await task.value }
        await register(registrar)
        XCTAssertEqual(posts.count, 1)
    }

    func testAnOldRegistrationIsRepostedAfterTheInterval() async {
        let registrar = makeRegistrar()
        await register(registrar)
        clock += VoIPRegistrar.reregisterInterval - 1
        await register(registrar)
        XCTAssertEqual(posts.count, 1, "not yet due")
        clock += 2
        await register(registrar)
        XCTAssertEqual(posts.count, 2)
    }

    func testAFailedPostIsRetriedOnTheNextRegister() async {
        let registrar = makeRegistrar()
        failNext = true
        await register(registrar)
        XCTAssertEqual(posts.count, 1)
        XCTAssertNil(registrar.registeredHosts[host])
        await register(registrar)
        XCTAssertEqual(posts.count, 2)
        XCTAssertNotNil(registrar.registeredHosts[host])
    }

    func testSignOutOfOneInstallLeavesOthersRegistered() async {
        let other = "other.example"
        installs = [host, other]
        let registrar = makeRegistrar()
        await register(registrar)
        XCTAssertEqual(Set(posts.map(\.host)), [host, other])
        registrar.forget(host: other)
        await register(registrar)
        XCTAssertEqual(posts.map(\.host).filter { $0 == host }.count, 1)
        XCTAssertEqual(posts.map(\.host).filter { $0 == other }.count, 2)
        XCTAssertNotNil(registrar.registeredHosts[host])
    }

    /// The didBecomeActive path, not the registrar alone (review of stage 2).
    func testBecomingActiveReRegistersVoIPAfterTheInterval() async {
        let registrar = makeRegistrar()
        var reopened = 0
        for task in BurrowBridgeViewController.handleBecameActive(registrar: registrar, reopenCall: { reopened += 1 }) {
            await task.value
        }
        XCTAssertEqual(posts.count, 1)
        for task in BurrowBridgeViewController.handleBecameActive(registrar: registrar, reopenCall: { reopened += 1 }) {
            await task.value
        }
        XCTAssertEqual(posts.count, 1, "a foreground inside the interval posts nothing")
        clock += VoIPRegistrar.reregisterInterval + 1
        for task in BurrowBridgeViewController.handleBecameActive(registrar: registrar, reopenCall: { reopened += 1 }) {
            await task.value
        }
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(reopened, 3)
    }
}
