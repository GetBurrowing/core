import Foundation

/// Task 01a17d1f stage 2: the shell's own recovery for a web load that never
/// lands. The first cold launch can show a blank web view; nothing in
/// Capacitor re-issues a load that failed provisionally or lost its WebContent
/// process before it committed (its `reload()` does nothing with no committed
/// URL), and the UI test used to hide that by relaunching the app.
///
/// `WebLoadTracingDelegate` drives this type. It remembers the request the
/// shell last issued and re-issues it (a fresh `load`, never `reload()`) on:
/// - a failed or provisionally failed navigation of that load, except a
///   cancellation (-999) that a newer shell load caused;
/// - a WebContent process termination;
/// - a watchdog that fires when nothing commits soon enough after a load;
/// - the same for a page that commits but does not finish loading (the
///   mechanism behind the blank first launch, task 01a17d1f).
///
/// Attempts are bounded per shell load and spaced by a short backoff. Pure
/// (the clock and the web view are injected) so it can be unit tested.
final class WebLoadRecovery {
    struct Config {
        var maxAttempts = 3
        /// Delay before re-issue attempt 1, 2, 3...; the last entry repeats.
        var backoff: [TimeInterval] = [0.5, 1, 2]
        /// Longest a load may go without committing. A cold runner took 13 s.
        var watchdog: TimeInterval = 25
        /// Initial committed load gets ten seconds without progress. A
        /// reissued/recreated load gets six; a second stalled commit must
        /// leave time for a fresh Capacitor bridge inside the UI wait.
        var finishBounds: [TimeInterval] = [10, 6, 6]
        /// A moving progress value cannot defer recovery indefinitely.
        var finishHardCaps: [TimeInterval] = [15, 8, 8]
    }

    private let config: Config
    private var load: (URLRequest) -> Void
    private var recreate: (URLRequest) -> Void
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private let log: (String) -> Void

    /// Called on didFinish of a page that a re-issue brought up.
    var onRecoveredPage: ((Int) -> Void)?
    /// Called once per epoch on didFinish of the load this type is waiting
    /// on: committed and finished, not the bootstrap page of another load,
    /// not exhausted, and no re-issue pending. A finish that lands after a
    /// re-issue (the old document finishing late, run 50143721849) does not
    /// count: the re-issue already cleared `committed`.
    var onSettled: (() -> Void)?
    var onExhausted: (() -> Void)?
    private(set) var hasRecreated = false
    private(set) var exhausted = false
    private var committedHangs = 0

    private(set) var intended: URLRequest?
    private(set) var attempts = 0
    private(set) var committed = false
    private(set) var finished = false
    private var lastProgress = 0.0
    private var progressTicks = 0
    /// Pages that finished loading after a re-issue.
    private(set) var recoveredPages = 0
    private var awaitingRecoveredCommit = false
    private var recoveredCommitSeen = false
    /// A main-frame provisional navigation started since the last re-issue.
    private var provisionalSinceReissue = false
    /// Invalidates every scheduled backoff and watchdog it was captured before.
    private var epoch = 0
    /// The epoch a retry was scheduled in. The retry runs only while the
    /// epoch is unchanged, so a retry is pending exactly when they match.
    private var retryEpoch: Int?
    /// The epoch `onSettled` last fired in.
    private var settledEpoch: Int?

    init(
        config: Config = Config(),
        load: @escaping (URLRequest) -> Void,
        recreate: ((URLRequest) -> Void)? = nil,
        schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
        },
        log: @escaping (String) -> Void = { message in WebLoadLog.logger.notice("\(message, privacy: .public)") }
    ) {
        self.config = config
        self.load = load
        self.recreate = recreate ?? load
        self.schedule = schedule
        self.log = log
    }

    /// A fresh Capacitor controller takes ownership of the same bounded session.
    func setLoadHandlers(load: @escaping (URLRequest) -> Void, recreate: @escaping (URLRequest) -> Void) {
        self.load = load
        self.recreate = recreate
    }

    // MARK: Events

    /// The shell is issuing a load (the caller issues it; this only records it).
    ///
    /// `recoverable: false` is a load that must never be issued twice: the
    /// sign-out's `/auth/logout` (task 01a1934d stage 7). Re-issued 25 s
    /// later, it signed the person out of the install they were signing back
    /// in to. It still supersedes whatever was pending, and nothing is armed.
    func shellLoad(_ request: URLRequest, recoverable: Bool = true) {
        guard recoverable else {
            abandon()
            return
        }
        epoch += 1
        intended = request
        attempts = 0
        hasRecreated = false
        exhausted = false
        committedHangs = 0
        committed = false
        finished = false
        lastProgress = 0
        awaitingRecoveredCommit = false
        recoveredCommitSeen = false
        provisionalSinceReissue = false
        armWatchdog()
    }

    /// The terminal error's Retry (task 01a23377 stage 4): the pending load
    /// (or `fallback`, the shell's boot request, when nothing is pending) is
    /// issued once more with the whole budget back: attempts, the recreate,
    /// the committed-hang count and the epoch all reset through `shellLoad`.
    func restart(fallback: URLRequest? = nil) {
        guard let request = intended ?? fallback else {
            log("recovery restart with nothing to load")
            return
        }
        log("recovery restart after exhausted=\(exhausted) attempts=\(attempts)")
        shellLoad(request)
        load(request)
    }

    static let handoffPath = "/auth/app/handoff"

    /// The pending load is a one-time handoff URL. Issued again later it is
    /// used up or expired, so the shell asks for a fresh one instead.
    var isHandoff: Bool { intended?.url?.path == Self.handoffPath }

    /// Forget the pending load: no watchdog, backoff or finish bound that
    /// was armed for it runs, and a failure reported for it is ignored. The
    /// next `shellLoad` or commit starts afresh.
    func abandon() {
        if intended != nil { log("recovery abandoned the pending load") }
        epoch += 1
        intended = nil
        attempts = 0
        committed = false
        finished = false
        awaitingRecoveredCommit = false
        recoveredCommitSeen = false
        provisionalSinceReissue = false
    }

    /// Capacitor's own bootstrap page (`capacitor://…/`), not a load the shell
    /// asked for: its commit or finish must not stand in for the intended one.
    private func isBootstrapOfAnotherLoad(_ url: URL?) -> Bool {
        guard let url, let intended, url.scheme == "capacitor", ["", "/", "/index.html"].contains(url.path) else { return false }
        return url.absoluteString != intended.url?.absoluteString
    }

    /// `didStartProvisionalNavigation`: a navigation is under way, so a
    /// re-issue was not swallowed (see `armReissueStartBound`).
    func didStartProvisional() {
        if awaitingRecoveredCommit { provisionalSinceReissue = true }
    }

    func didCommit(url: URL?) {
        guard !exhausted else { return }
        if isBootstrapOfAnotherLoad(url) {
            log("recovery ignored commit of the bootstrap page")
            return
        }
        epoch += 1
        committed = true
        finished = false
        armFinishWatchdog()
        // Whatever is on screen now is what a later termination restores.
        if let url { intended = URLRequest(url: url) }
        if awaitingRecoveredCommit {
            awaitingRecoveredCommit = false
            recoveredCommitSeen = true
        }
    }

    func didFinish(url: URL? = nil) {
        guard !exhausted else { return }
        if isBootstrapOfAnotherLoad(url) {
            log("recovery ignored finish of the bootstrap page")
            return
        }
        // No epoch bump: a retry already scheduled (a termination reported
        // just after the finish) must still run. The finish bound checks
        // `finished` itself.
        finished = true
        if awaitingRecoveredCommit, !committed, retryEpoch != epoch {
            armReissueStartBound()
        }
        if recoveredCommitSeen {
            recoveredCommitSeen = false
            recoveredPages += 1
            log("recovery recovered pages=\(recoveredPages)")
            onRecoveredPage?(recoveredPages)
        }
        settleIfCurrent()
    }

    private func settleIfCurrent() {
        guard committed, finished, !exhausted, retryEpoch != epoch, settledEpoch != epoch else { return }
        settledEpoch = epoch
        onSettled?()
    }

    /// `didFail` or `didFailProvisionalNavigation`. `url` is the failing URL
    /// when the error or the web view names one.
    func failed(url: URL?, domain: String, code: Int) {
        guard let intended else { return }
        guard !committed else {
            log("recovery ignored failure after commit \(domain) \(code)")
            return
        }
        if let url, url.absoluteString != intended.url?.absoluteString {
            log("recovery ignored failure of a different load \(domain) \(code)")
            return
        }
        if url == nil, domain == NSURLErrorDomain, code == NSURLErrorCancelled {
            log("recovery ignored cancellation (superseded) \(domain) \(code)")
            return
        }
        scheduleRetry("failed \(domain) \(code)")
    }

    func terminated() {
        guard intended != nil else { return }
        scheduleRetry("terminated")
    }

    // MARK: Retry

    private func scheduleRetry(_ reason: String) {
        guard !exhausted else { return }
        guard !hasRecreated, attempts < config.maxAttempts else {
            epoch += 1
            exhausted = true
            log("recovery exhausted attempts=\(attempts) reason=\(reason)")
            onExhausted?()
            return
        }
        epoch += 1
        let captured = epoch
        retryEpoch = captured
        let delay = config.backoff.isEmpty ? 0 : config.backoff[min(attempts, config.backoff.count - 1)]
        log("recovery scheduled attempt=\(attempts + 1) delay=\(delay) reason=\(reason)")
        schedule(delay) { [weak self] in
            guard let self, self.epoch == captured else { return }
            self.reissue(reason)
        }
    }

    private func reissue(_ reason: String) {
        guard let intended, attempts < config.maxAttempts else { return }
        attempts += 1
        epoch += 1
        committed = false
        finished = false
        lastProgress = 0
        awaitingRecoveredCommit = true
        provisionalSinceReissue = false
        if committedHangs >= 2 {
            hasRecreated = true
            log("recovery recreate attempt=\(attempts) reason=\(reason)")
            recreate(intended)
        } else {
            log("recovery reissue attempt=\(attempts) reason=\(reason)")
            load(intended)
        }
        armWatchdog()
    }

    /// `WKWebView.estimatedProgress`. A load that is still moving is left alone.
    func progress(_ value: Double) {
        guard value > lastProgress else { return }
        lastProgress = value
        progressTicks += 1
    }

    private func armFinishWatchdog() {
        let bounds = config.finishBounds
        let bound = bounds.isEmpty ? 10 : bounds[min(attempts, bounds.count - 1)]
        armFinishWatchdog(epoch: epoch, ticks: progressTicks, bound: bound)
        let caps = config.finishHardCaps
        let cap = caps.isEmpty ? bound : caps[min(attempts, caps.count - 1)]
        let captured = epoch
        schedule(cap) { [weak self] in
            guard let self, self.epoch == captured, self.committed, !self.finished else { return }
            self.commitWithoutFinish("hard cap")
        }
    }

    private func commitWithoutFinish(_ reason: String) {
        committedHangs += 1
        log("recovery committed but did not finish (\(reason))")
        scheduleRetry("commit without finish")
    }

    /// Task 01a285d6 stage 3: the document a re-issue replaces finished
    /// late, after the re-issue ran. The re-issue normally starts its own
    /// navigation and commits (run 50143721849). In the failing local run it
    /// never did: the stale finish dropped `inFlight` to 0 and no provisional
    /// start or commit followed, so nothing settled until the 25 s no-commit
    /// watchdog, past the UI test's wait. If no provisional navigation has
    /// started and nothing committed within this attempt's finish bound, the
    /// view swallowed the re-issue: count it as a hang of this view (so the
    /// next step of the ladder recreates the shell after two) and retry
    /// under the usual attempt budget.
    private func armReissueStartBound() {
        let bounds = config.finishBounds
        let bound = bounds.isEmpty ? 10 : bounds[min(attempts, bounds.count - 1)]
        let captured = epoch
        log("recovery stale finish while the re-issue is outstanding")
        schedule(bound) { [weak self] in
            guard let self, self.epoch == captured, !self.committed, !self.provisionalSinceReissue else { return }
            self.committedHangs += 1
            self.log("recovery re-issue never started after a stale finish")
            self.scheduleRetry("re-issue did not start")
        }
    }

    private func armFinishWatchdog(epoch captured: Int, ticks: Int, bound: TimeInterval) {
        schedule(bound) { [weak self] in
            guard let self, self.epoch == captured, self.committed, !self.finished else { return }
            if self.progressTicks != ticks {
                self.log("recovery finish bound passed but the load is still progressing")
                self.armFinishWatchdog(epoch: captured, ticks: self.progressTicks, bound: bound)
                return
            }
            self.commitWithoutFinish("no progress")
        }
    }

    private func armWatchdog() {
        let captured = epoch
        schedule(config.watchdog) { [weak self] in
            guard let self, self.epoch == captured, !self.committed else { return }
            self.log("recovery watchdog fired")
            self.scheduleRetry("watchdog")
        }
    }
}
