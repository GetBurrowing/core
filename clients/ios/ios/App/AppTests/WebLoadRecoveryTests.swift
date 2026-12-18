import WebKit
import XCTest

@testable import App

/// Task 01a17d1f stage 2: WebLoadRecovery against a fake loader and a manual
/// clock.
final class WebLoadRecoveryTests: XCTestCase {
    private var loads: [URLRequest] = []
    private var timers: [(delay: TimeInterval, due: TimeInterval, block: () -> Void)] = []
    private var lines: [String] = []
    private var recreates: [URLRequest] = []
    private var clock: TimeInterval = 0
    private var errors = 0

    private let fixture = URLRequest(url: URL(string: "capacitor://localhost/tabbar-fixture.html")!)
    private let other = URLRequest(url: URL(string: "capacitor://localhost/other.html")!)

    private func makeRecovery() -> WebLoadRecovery {
        loads = []
        timers = []
        lines = []
        recreates = []
        clock = 0
        errors = 0
        let recovery = WebLoadRecovery(
            load: { self.loads.append($0) },
            recreate: { self.recreates.append($0) },
            schedule: { delay, block in self.timers.append((delay, self.clock + delay, block)) },
            log: { self.lines.append($0) })
        recovery.onExhausted = { self.errors += 1 }
        return recovery
    }

    /// Advance past cancelled timers to the next observable recovery event.
    private func fire() {
        let before = lines.count
        while let next = timers.indices.min(by: { timers[$0].due < timers[$1].due }) {
            let timer = timers.remove(at: next)
            clock = timer.due
            timer.block()
            if lines.count != before { return }
        }
    }

    func testProvisionalFailureReissuesTheLoad() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertTrue(loads.isEmpty, "the re-issue waits out the backoff")
        fire()
        XCTAssertEqual(loads.map(\.url), [fixture.url])
        XCTAssertEqual(recovery.attempts, 1)
    }

    func testFailureAfterTheProvisionalPhaseReissuesToo() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.failed(url: nil, domain: "WebKitErrorDomain", code: 102)
        fire()
        XCTAssertEqual(loads.map(\.url), [fixture.url])
    }

    func testTerminationReissuesALoadNotAReload() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.didFinish()
        recovery.terminated()
        fire()
        XCTAssertEqual(loads.map(\.url), [fixture.url])
        XCTAssertFalse(recovery.committed)
    }

    func testTerminationRestoresWhatWasOnScreenNotTheFirstLoad() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.didCommit(url: other.url)
        recovery.terminated()
        fire()
        XCTAssertEqual(loads.map(\.url), [other.url])
    }

    func testTerminationBeforeAnyCommitReissuesTheShellsLoad() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.terminated()
        fire()
        XCTAssertEqual(loads.map(\.url), [fixture.url])
    }

    func testCancellationBySupersedingLoadIsNotRetried() {
        let recovery = makeRecovery()
        recovery.shellLoad(other)
        recovery.shellLoad(fixture)
        // The first load's cancellation arrives after the second was issued.
        recovery.failed(url: other.url, domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        recovery.failed(url: nil, domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        // Nothing was scheduled for either cancellation: the only timers are
        // the two loads' watchdogs.
        XCTAssertTrue(loads.isEmpty)
        XCTAssertEqual(timers.count, 2)
        XCTAssertFalse(lines.contains { $0.contains("scheduled") })
        XCTAssertEqual(lines.filter { $0.contains("ignored") }.count, 2)
    }

    func testCancellationOfTheCurrentLoadIsRetried() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        fire()
        XCTAssertEqual(loads.map(\.url), [fixture.url])
    }

    func testFailureAfterCommitIsNotRetried() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        fire()
        XCTAssertTrue(loads.isEmpty)
    }

    func testWatchdogReissuesAfterNoCommit() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        XCTAssertEqual(timers.map(\.delay), [WebLoadRecovery.Config().watchdog])
        fire()  // the watchdog: schedules the backoff
        XCTAssertTrue(loads.isEmpty)
        fire()  // the backoff
        XCTAssertEqual(loads.map(\.url), [fixture.url])
    }

    func testCommitWithoutFinishReissuesTheLoad() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        XCTAssertEqual(
            timers.map(\.delay), [WebLoadRecovery.Config().watchdog, WebLoadRecovery.Config().finishBounds[0], WebLoadRecovery.Config().finishHardCaps[0]])
        fire()  // the finish bound: schedules the backoff (the stale no-commit watchdog does nothing)
        XCTAssertTrue(loads.isEmpty)
        XCTAssertTrue(lines.contains { $0.contains("did not finish") })
        fire()  // the backoff
        XCTAssertEqual(loads.map(\.url), [fixture.url])
        XCTAssertEqual(recovery.attempts, 1)
    }

    /// A slow but healthy device: the first load needs 15 s, so the 10 s bound
    /// re-issues it once; the re-issue gets 20 s, finishes inside it, and the
    /// budget is not exhausted.
    func testASlowLoadLandsOnTheSecondAttemptAndDoesNotExhaust() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        XCTAssertTrue(timers.contains { $0.delay == 10 })
        fire()  // 10 s: not finished, no progress
        fire()  // backoff: the re-issue
        XCTAssertEqual(loads.count, 1)
        recovery.didCommit(url: fixture.url)
        XCTAssertTrue(timers.contains { $0.delay == 6 }, "attempt two has a shorter finish bound")
        recovery.didFinish(url: fixture.url)  // lands at 15 s
        fire()
        fire()
        XCTAssertEqual(loads.count, 1)
        XCTAssertEqual(recovery.attempts, 1)
        XCTAssertFalse(lines.contains { $0.contains("exhausted") })
    }

    func testSecondHangRecreatesEvenWhenProgressContinues() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        fire()  // first stalled commit
        fire()  // first reissue
        recovery.didCommit(url: fixture.url)
        recovery.progress(0.3)
        fire()  // six-second soft bound leaves progress alone
        XCTAssertTrue(recreates.isEmpty)
        recovery.progress(0.6)
        fire()  // eight-second hard cap cannot be extended
        fire()  // recreate backoff
        XCTAssertEqual(loads.map(\.url), [fixture.url])
        XCTAssertEqual(recreates.map(\.url), [fixture.url])
        XCTAssertTrue(recovery.hasRecreated)
        XCTAssertEqual(recovery.attempts, 2)
        XCTAssertLessThanOrEqual(clock, 20)
        XCTAssertTrue(lines.contains { $0.contains("hard cap") })
    }

    func testALoadStillProgressingIsNotReissued() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.progress(0.3)
        fire()  // the bound passes, but the load moved
        XCTAssertFalse(lines.contains { $0.contains("did not finish") })
        XCTAssertTrue(lines.contains { $0.contains("still progressing") })
        XCTAssertEqual(timers.last?.delay, 10, "the soft bound checks again; the independent hard cap stays armed")
        fire()  // no further progress
        fire()
        XCTAssertEqual(loads.map(\.url), [fixture.url])
    }

    func testATerminationReportedAfterTheFinishStillReissues() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.terminated()
        recovery.didFinish(url: fixture.url)  // the finish lands after the termination was scheduled
        fire()
        fire()
        XCTAssertEqual(loads.map(\.url), [fixture.url])
    }

    func testFinishDisarmsTheFinishBound() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.didFinish()
        fire()
        fire()
        XCTAssertTrue(loads.isEmpty)
        XCTAssertFalse(lines.contains { $0.contains("did not finish") })
    }

    func testCommitWithoutFinishIsBoundedLikeAnyOtherFailure() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        for _ in 0..<4 {
            fire()  // the finish bound
            fire()  // the backoff, then the re-issue
            recovery.didCommit(url: fixture.url)  // it commits again, and again never finishes
        }
        XCTAssertEqual(loads.count, 1)
        XCTAssertEqual(recreates.count, 1)
        XCTAssertEqual(errors, 1)
        XCTAssertTrue(recovery.exhausted)
        XCTAssertTrue(lines.contains { $0.contains("exhausted") })
    }

    func testTheBootstrapPageDoesNotStandInForTheIntendedLoad() {
        let recovery = makeRecovery()
        let bootstrap = URL(string: "capacitor://localhost/")!
        recovery.shellLoad(fixture)
        recovery.didCommit(url: bootstrap)
        recovery.didFinish(url: bootstrap)
        XCTAssertFalse(recovery.committed)
        // The intended load then fails: it is still retried.
        recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        fire()
        fire()
        XCTAssertEqual(loads.map(\.url), [fixture.url])
    }

    func testCommitDisarmsTheWatchdog() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.didFinish(url: fixture.url)
        fire()
        fire()
        XCTAssertTrue(loads.isEmpty)
    }

    func testAttemptsAreBoundedAndBackedOff() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        var delays: [TimeInterval] = []
        for _ in 0..<6 {
            recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
            if let last = timers.last, lines.last?.contains("scheduled") == true { delays.append(last.delay) }
            fire()
        }
        XCTAssertEqual(loads.count, 3)
        XCTAssertEqual(recovery.attempts, 3)
        XCTAssertEqual(delays, [0.5, 1, 2])
        XCTAssertTrue(lines.contains { $0.contains("exhausted") })
    }

    func testANewShellLoadStartsAFreshBudget() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        for _ in 0..<3 {
            recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
            fire()
        }
        recovery.shellLoad(other)
        XCTAssertEqual(recovery.attempts, 0)
        recovery.failed(url: other.url, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        fire()
        XCTAssertEqual(loads.last?.url, other.url)
    }

    /// Task 01a23377 stage 4: the terminal error's Retry runs the whole
    /// budget again, with exactly one new load of the boot request.
    func testRestartAfterExhaustionReissuesTheBootRequestWithAFreshBudget() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        for _ in 0..<4 {
            recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
            fire()
        }
        XCTAssertTrue(recovery.exhausted)
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(recovery.attempts, 3)
        let before = loads.count

        recovery.restart()

        XCTAssertEqual(loads.count, before + 1, "Retry issues exactly one load")
        XCTAssertEqual(loads.last?.url, fixture.url)
        XCTAssertEqual(recovery.attempts, 0)
        XCTAssertFalse(recovery.exhausted)
        XCTAssertFalse(recovery.hasRecreated)

        // A fresh budget: a failure now is retried again, not exhausted.
        recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        fire()
        XCTAssertEqual(loads.count, before + 2)
        XCTAssertEqual(recovery.attempts, 1)
        XCTAssertEqual(errors, 1)
    }

    func testRestartWithNothingPendingLoadsTheFallback() {
        let recovery = makeRecovery()
        recovery.restart(fallback: other)
        XCTAssertEqual(loads.map(\.url), [other.url])
        XCTAssertEqual(recovery.intended?.url, other.url)
    }

    func testARecoveredPageIsCountedAndReported() {
        let recovery = makeRecovery()
        var reported: [Int] = []
        recovery.onRecoveredPage = { reported.append($0) }
        recovery.shellLoad(fixture)
        recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        fire()
        recovery.didCommit(url: fixture.url)
        recovery.didFinish()
        XCTAssertEqual(reported, [1])
        // A page that needed no recovery reports nothing.
        recovery.shellLoad(other)
        recovery.didCommit(url: other.url)
        recovery.didFinish()
        XCTAssertEqual(reported, [1])
    }

    // MARK: Settled (task 01a285d6)

    /// Run 50143721849 (ipad), in its order: the fixture commits and does not
    /// finish; the bound re-issues it; the OLD document then finishes late;
    /// the re-issue commits and does not finish either; the shell is
    /// recreated; its load commits and finishes. Settled fires once, on that
    /// last finish, never on the late finish of the document being replaced.
    func testSettledFiresOnceOnTheRecreatedLoadInTheFailingRunsOrder() {
        let recovery = makeRecovery()
        var settled: [(recovered: Int, recreated: Bool)] = []
        recovery.onSettled = { settled.append((recovery.recoveredPages, recovery.hasRecreated)) }
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)  // 20:19:08.4
        fire()  // 20:19:18.5: the finish bound, no progress
        XCTAssertTrue(loads.isEmpty)
        fire()  // 20:19:19.05: the re-issue
        XCTAssertEqual(loads.map(\.url), [fixture.url])
        recovery.didFinish(url: fixture.url)  // 20:19:19.683: the old document finishes late
        XCTAssertTrue(settled.isEmpty, "a finish after the re-issue is not the intended load settling")
        recovery.didCommit(url: fixture.url)  // 20:19:21.8: the re-issue commits
        fire()  // the shorter bound, no progress
        fire()  // 20:19:28.99: recreate
        XCTAssertEqual(recreates.map(\.url), [fixture.url])
        XCTAssertTrue(settled.isEmpty)
        recovery.didCommit(url: fixture.url)  // the recreated shell's load
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled.count, 1)
        XCTAssertEqual(settled.first?.recovered, 1)
        XCTAssertEqual(settled.first?.recreated, true)
        // Nothing left to run re-issues it or settles it again.
        recovery.didFinish(url: fixture.url)
        advance(120)
        XCTAssertEqual(settled.count, 1)
        XCTAssertEqual(loads.count, 1)
        XCTAssertEqual(recreates.count, 1)
    }

    /// Stage 3, the gate's local run (testContractLight iteration 4): the
    /// fixture commits; 10 s with no finish; the bound re-issues it; the OLD
    /// document then finishes; after that nothing: no provisional start, no
    /// commit. Before the fix only the 25 s no-commit watchdog moved it on,
    /// past the UI test's 30 s wait. Now the swallowed re-issue escalates
    /// within the attempt's finish bound, to a recreate (the view's second
    /// hang), and settled fires once, on the recreated load only.
    func testAReissueSwallowedByAStaleFinishEscalatesAndSettlesOnTheNewLoad() {
        let recovery = makeRecovery()
        var settled: [(recovered: Int, recreated: Bool)] = []
        recovery.onSettled = { settled.append((recovery.recoveredPages, recovery.hasRecreated)) }
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)  // didCommit
        fire()  // +10 s: committed but did not finish (no progress)
        XCTAssertEqual(clock, 10)
        fire()  // the re-issue, attempt 1
        XCTAssertEqual(loads.map(\.url), [fixture.url])
        XCTAssertEqual(recovery.attempts, 1)
        let reissuedAt = clock
        clock += 1.76
        recovery.didFinish(url: fixture.url)  // the stale document's finish (inFlight=0)
        XCTAssertTrue(settled.isEmpty, "the stale document's finish is not the re-issued load settling")
        // Then nothing at all. Recovery must not wait for the 25 s watchdog.
        fire()
        XCTAssertTrue(
            lines.contains("recovery re-issue never started after a stale finish"),
            "the swallowed re-issue escalates; log: \(lines)")
        XCTAssertLessThan(clock - reissuedAt, 25, "escalated inside the no-commit watchdog")
        fire()  // the backoff runs out: second hang of this view, recreate
        XCTAssertEqual(recreates.map(\.url), [fixture.url])
        XCTAssertEqual(loads.count, 1, "the swallowing view is not asked again")
        XCTAssertEqual(recovery.attempts, 2)
        XCTAssertFalse(recovery.exhausted)
        XCTAssertTrue(settled.isEmpty)
        // The recreated shell's load.
        recovery.didStartProvisional()
        recovery.didCommit(url: fixture.url)
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled.count, 1)
        XCTAssertEqual(settled.first?.recovered, 1)
        XCTAssertEqual(settled.first?.recreated, true)
        recovery.didFinish(url: fixture.url)
        advance(120)
        XCTAssertEqual(settled.count, 1, "exactly once")
        XCTAssertEqual(recreates.count, 1)
        XCTAssertEqual(loads.count, 1)
        XCTAssertEqual(errors, 0)
    }

    /// The same stale finish, but the re-issue did start its own navigation:
    /// that load keeps the ordinary no-commit watchdog, no early escalation.
    func testAStaleFinishDoesNotEscalateOnceTheReissueHasStarted() {
        let recovery = makeRecovery()
        var settled = 0
        recovery.onSettled = { settled += 1 }
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        fire()
        fire()  // the re-issue
        recovery.didStartProvisional()
        recovery.didFinish(url: fixture.url)  // the stale document
        advance(20)
        XCTAssertFalse(lines.contains("recovery re-issue never started after a stale finish"))
        XCTAssertTrue(recreates.isEmpty)
        XCTAssertEqual(loads.count, 1)
        recovery.didCommit(url: fixture.url)  // a slow commit, still inside the watchdog
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled, 1)
        XCTAssertTrue(recreates.isEmpty)
    }

    func testSettledFiresOnAPlainCommitThenFinish() {
        let recovery = makeRecovery()
        var settled = 0
        recovery.onSettled = { settled += 1 }
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        XCTAssertEqual(settled, 0, "a commit is not settled")
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled, 1)
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled, 1, "at most once per epoch")
    }

    /// A finish inside the backoff of an already scheduled re-issue: the
    /// re-issue still runs, so this document is not the settled one.
    func testSettledDoesNotFireWhileAReissueIsPending() {
        let recovery = makeRecovery()
        var settled = 0
        recovery.onSettled = { settled += 1 }
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        fire()  // the finish bound schedules the re-issue
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled, 0)
        fire()  // the re-issue runs anyway
        XCTAssertEqual(loads.map(\.url), [fixture.url])
        recovery.didCommit(url: fixture.url)
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled, 1)
    }

    func testSettledDoesNotFireAfterExhaustion() {
        let recovery = makeRecovery()
        var settled = 0
        recovery.onSettled = { settled += 1 }
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        for _ in 0..<4 {
            fire()
            fire()
            recovery.didCommit(url: fixture.url)
        }
        XCTAssertTrue(recovery.exhausted)
        recovery.didCommit(url: fixture.url)
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled, 0)
    }

    /// Task 01a28836: an in-fixture navigation (a link to `?mode=silent`)
    /// commits and finishes a new document after the shell's load settled.
    /// It is settled once more, so the new page gets its own stamp.
    func testAnInPageNavigationAfterASettledLoadSettlesOnceMore() {
        let recovery = makeRecovery()
        var settled = 0
        recovery.onSettled = { settled += 1 }
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled, 1)
        let silent = URL(string: "capacitor://localhost/tabbar-fixture.html?mode=silent")!
        recovery.didCommit(url: silent)
        XCTAssertEqual(settled, 1, "the new page's commit is not settled")
        recovery.didFinish(url: silent)
        XCTAssertEqual(settled, 2, "the new page settles exactly once")
        recovery.didFinish(url: silent)
        XCTAssertEqual(settled, 2)
    }

    /// A second didFinish with no new commit is the same document: no
    /// second stamp.
    func testAFinishWithoutANewCommitDoesNotSettleAgain() {
        let recovery = makeRecovery()
        var settled = 0
        recovery.onSettled = { settled += 1 }
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled, 1)
        recovery.didFinish(url: fixture.url)
        recovery.didFinish(url: URL(string: "capacitor://localhost/tabbar-fixture.html?mode=auto")!)
        XCTAssertEqual(settled, 1)
    }

    func testSettledDoesNotFireForTheCapacitorBootstrapPage() {
        let recovery = makeRecovery()
        var settled = 0
        recovery.onSettled = { settled += 1 }
        let bootstrap = URL(string: "capacitor://localhost/")!
        recovery.shellLoad(fixture)
        recovery.didCommit(url: bootstrap)
        recovery.didFinish(url: bootstrap)
        XCTAssertEqual(settled, 0)
        recovery.didCommit(url: fixture.url)
        recovery.didFinish(url: fixture.url)
        XCTAssertEqual(settled, 1)
    }

    // MARK: Sign-out (task 01a1934d stage 7)

    private let logout = URLRequest(url: URL(string: "https://burrow.example.net/auth/logout")!)

    /// Runs every timer due by `seconds` from now, in order.
    private func advance(_ seconds: TimeInterval) {
        let until = clock + seconds
        while let next = timers.indices.filter({ timers[$0].due <= until }).min(by: { timers[$0].due < timers[$1].due }) {
            let timer = timers.remove(at: next)
            clock = timer.due
            timer.block()
        }
        clock = until
    }

    /// The App Review case: the sign-out's /auth/logout, cancelled when its
    /// end-session redirect finished the sign-out, came back 25 s later from
    /// the watchdog and signed the person out of their next sign-in.
    func testTheSignOutLoadIsNeverReissued() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.didCommit(url: fixture.url)
        recovery.didFinish()
        recovery.shellLoad(logout, recoverable: false)
        // WebKit reports the cancelled redirect against the page on screen.
        recovery.failed(url: fixture.url, domain: "WebKitErrorDomain", code: 102)
        recovery.failed(url: logout.url, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        recovery.terminated()
        advance(120)
        XCTAssertTrue(loads.isEmpty, "re-issued \(loads.map { $0.url?.path ?? "?" })")
        XCTAssertTrue(recreates.isEmpty)
        XCTAssertFalse(lines.contains("recovery watchdog fired"))
    }

    /// Finishing a sign-out drops whatever load recovery still held.
    func testAbandonDropsThePendingLoad() {
        let recovery = makeRecovery()
        recovery.shellLoad(fixture)
        recovery.abandon()
        recovery.failed(url: fixture.url, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        advance(120)
        XCTAssertTrue(loads.isEmpty, "re-issued \(loads.map { $0.url?.path ?? "?" })")
        // The next shell load is recovered as usual.
        recovery.shellLoad(other)
        advance(30)
        XCTAssertEqual(loads.map(\.url), [other.url])
    }
}

#if DEBUG
    final class LaunchHeartbeatStateTests: XCTestCase {
        func testBlockedMainHasOnePendingPulseAndReportsBeforeItResumes() {
            var state = LaunchHeartbeatState(now: 0)
            guard let pulse = state.tick(now: 0.1).pulse else {
                XCTFail("missing pulse")
                return
            }
            XCTAssertNil(state.tick(now: 0.2).pulse)
            let stalled = state.tick(now: 0.4)
            XCTAssertNil(stalled.pulse)
            XCTAssertEqual(stalled.mainDrift ?? -1, 0.3, accuracy: 0.0001)
            XCTAssertNil(state.tick(now: 0.5).mainDrift, "do not log the same stall at 10 Hz")
            XCTAssertEqual(state.acknowledge(pulse.id, now: 0.6) ?? -1, 0.5, accuracy: 0.0001)
            XCTAssertNotNil(state.tick(now: 0.7).pulse)
        }

        func testDelayedSamplerDoesNotGetLabelledAsMainStarvation() {
            var state = LaunchHeartbeatState(now: 0)
            guard let pulse = state.tick(now: 0.1).pulse else {
                XCTFail("missing pulse")
                return
            }
            XCTAssertNil(state.acknowledge(pulse.id, now: 0.101))
            let late = state.tick(now: 0.6)
            XCTAssertEqual(late.samplerDrift ?? -1, 0.4, accuracy: 0.0001)
            XCTAssertNil(late.mainDrift)
            XCTAssertNotNil(late.pulse)
        }

        func testThresholdIsStrictlyOver250Milliseconds() {
            var state = LaunchHeartbeatState(now: 0)
            guard let pulse = state.tick(now: 0).pulse else {
                XCTFail("missing pulse")
                return
            }
            XCTAssertNil(state.acknowledge(pulse.id, now: 0.25))
            guard let next = state.tick(now: 1).pulse else {
                XCTFail("missing next pulse")
                return
            }
            XCTAssertNotNil(state.acknowledge(next.id, now: 1.251))
        }
    }

    final class SchemeTaskTraceTests: XCTestCase {
        @MainActor
        private final class FakeTask: NSObject, WKURLSchemeTask {
            let request: URLRequest
            var events: [String] = []
            init(_ request: URLRequest) { self.request = request }
            func didReceive(_ response: URLResponse) { events.append("response") }
            func didReceive(_ data: Data) { events.append("data:\(data.count)") }
            func didFinish() { events.append("finish") }
            func didFailWithError(_ error: Error) { events.append("fail") }
        }

        @MainActor
        func testProxyForwardsRequestAndCallbacksAndLogsTerminalAfterForwarding() {
            var request = URLRequest(url: URL(string: "capacitor://localhost/fixture.html?secret=hidden")!)
            request.httpMethod = "POST"
            request.httpBody = Data([1, 2])
            let original = FakeTask(request)
            var lines: [String] = []
            var ended = 0
            let proxy = TracedSchemeTask(
                task: original, id: "test", now: { 1 }, log: { lines.append($0) },
                onEnd: {
                    XCTAssertEqual(original.events.last, "finish")
                    ended += 1
                })
            XCTAssertEqual(proxy.request, request)
            proxy.didReceive(URLResponse(url: request.url!, mimeType: "text/html", expectedContentLength: 2, textEncodingName: nil))
            proxy.didReceive(Data([1, 2]))
            proxy.didFinish()
            XCTAssertEqual(original.events, ["response", "data:2", "finish"])
            XCTAssertEqual(ended, 1)
            XCTAssertTrue(lines.last?.contains("end outcome=finished") == true)
            XCTAssertTrue(lines.allSatisfy { !$0.contains("secret") && !$0.contains("localhost") })
        }

        @MainActor
        func testFailureStillReachesWebKitAndEndsTheTrace() {
            let original = FakeTask(URLRequest(url: URL(string: "capacitor://localhost/missing")!))
            var lines: [String] = []
            var ended = 0
            let proxy = TracedSchemeTask(
                task: original, id: "test", log: { lines.append($0) },
                onEnd: {
                    XCTAssertEqual(original.events.last, "fail")
                    ended += 1
                })
            proxy.didFailWithError(URLError(.fileDoesNotExist))
            XCTAssertEqual(original.events, ["fail"])
            XCTAssertEqual(ended, 1)
            XCTAssertTrue(lines.last?.contains("end outcome=failed") == true)
        }
    }
#endif
