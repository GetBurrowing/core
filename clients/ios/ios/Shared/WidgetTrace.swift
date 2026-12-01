#if DEBUG
    import Foundation

    /// Debug builds ONLY (task 01a21e75 plan v2 stage 2): one line per install
    /// per widget timeline fetch, appended to `Library/Caches/widget-trace.log`
    /// in the App Group container, so a device build can say which link of the
    /// widget fetch failed (the install list, the shared-Keychain bearer, or
    /// the request) without a debugger attached. Pull it with
    /// `xcrun devicectl device copy from --domain-type appGroupDataContainer`.
    ///
    /// A line carries ids and statuses ONLY:
    ///
    ///     2026-12-01T13:00:00Z kind=feed appgroup=yes install=0 bearer=yes http=200 decode=ok cache=hit
    ///
    /// - `install` is the index in the saved install list, never the host or
    ///   its name; `none` when no install is saved.
    /// - `http` is a status, `timeout`, `network <URLError code>` or `skipped`
    ///   (no request: no bearer, or a cached feed young enough to reuse).
    /// - `decode` is `ok`, `fail`, or `-` when no body was decoded.
    /// - `cache` says whether the App Group held this install's last answer
    ///   before the fetch.
    ///
    /// Never a token, a host, a name or any text from the server: `Line` has
    /// no field that could hold one. The whole file, and every call into it,
    /// is inside `#if DEBUG`, so a Release build compiles none of it.
    enum WidgetTrace {
        static let fileName = "widget-trace.log"
        static let maxLines = 200

        /// One install's outcome, from the fetch closure.
        struct Outcome: Equatable, Sendable {
            var http: String
            var decode: String

            static let skipped = Outcome(http: "skipped", decode: "-")
            static let timedOut = Outcome(http: "timeout", decode: "-")

            /// A success with the status the client saw. A success with no
            /// request (a feed young enough to reuse) is `skipped`.
            static func ok(status: Int?) -> Outcome { status.map { Outcome(http: String($0), decode: "ok") } ?? .skipped }

            /// The step a fetch error names. Only the status and error code are
            /// read; any server text a refusal carries is dropped.
            static func failure(_ error: Error, status: Int? = nil) -> Outcome {
                if let failure = error as? BurrowAPIClient.Failure {
                    switch failure {
                    case .notSignedIn: return .skipped
                    case .status(let code), .refused(let code, _): return Outcome(http: String(code), decode: "-")
                    case .badResponse: return Outcome(http: String(status ?? 200), decode: "fail")
                    case .tooLarge: return Outcome(http: String(status ?? 413), decode: "-")
                    }
                }
                if error is InstallFanout.TimedOut || error is CancellationError { return .timedOut }
                if let url = error as? URLError {
                    // `cancelled`: InstallFanout's timeout cancelled the request.
                    return url.code == .timedOut || url.code == .cancelled ? .timedOut : Outcome(http: "network \(url.errorCode)", decode: "-")
                }
                return Outcome(http: "network", decode: "-")
            }
        }

        /// One rendered line. No field can hold a host, a name or a token.
        struct Line: Equatable {
            var kind: String
            var appGroup: Bool
            var install: Int?
            var bearer: Bool
            var outcome: Outcome
            var cacheHit: Bool

            func render(at date: Date) -> String {
                [
                    WidgetTrace.timestamp(date),
                    "kind=\(kind)",
                    "appgroup=\(appGroup ? "yes" : "no")",
                    "install=\(install.map(String.init) ?? "none")",
                    "bearer=\(bearer ? "yes" : "no")",
                    "http=\(outcome.http)",
                    "decode=\(outcome.decode)",
                    "cache=\(cacheHit ? "hit" : "miss")",
                ].joined(separator: " ")
            }
        }

        /// The lines for one timeline fetch: one per covered install, or a
        /// single `install=none` line when the App Group gave no install list.
        static func lines(
            kind: String, appGroupReadable: Bool, saved: [Install], covered: [Install], signedIn: (String) -> Bool,
            cacheHit: (String) -> Bool, outcomes: [String: Outcome]
        ) -> [Line] {
            let appGroup = appGroupReadable && !saved.isEmpty
            guard appGroup, !covered.isEmpty else {
                return [Line(kind: kind, appGroup: appGroup, install: nil, bearer: false, outcome: .skipped, cacheHit: false)]
            }
            return covered.map { install in
                let bearer = signedIn(install.host)
                // A signed-in install with no recorded outcome was given up on
                // by InstallFanout's timeout before its closure finished.
                let outcome = bearer ? (outcomes[install.host] ?? .timedOut) : .skipped
                return Line(
                    kind: kind, appGroup: appGroup, install: saved.firstIndex { $0.host == install.host }, bearer: bearer,
                    outcome: outcome, cacheHit: cacheHit(install.host))
            }
        }

        // MARK: Collecting outcomes across the fan-out

        /// Each host's outcome, written from the fan-out's concurrent fetch
        /// closures. Keyed by host in memory only; the host never reaches a line.
        final class Outcomes: @unchecked Sendable {
            private let lock = NSLock()
            private var byHost: [String: Outcome] = [:]

            func record(_ outcome: Outcome, for host: String) {
                lock.lock()
                defer { lock.unlock() }
                byHost[host] = outcome
            }

            var all: [String: Outcome] {
                lock.lock()
                defer { lock.unlock() }
                return byHost
            }

            /// Runs `fetch`, recording its outcome (with the HTTP status the
            /// client saw) for `host`.
            func run<T>(host: String, _ fetch: () async throws -> T) async throws -> T {
                let probe = Probe()
                do {
                    let value = try await WidgetTrace.$probe.withValue(probe) { try await fetch() }
                    record(.ok(status: probe.status), for: host)
                    return value
                } catch {
                    record(.failure(error, status: probe.status), for: host)
                    throw error
                }
            }
        }

        /// Where `BurrowAPIClient` leaves the status of a request made inside
        /// `Outcomes.run`.
        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int?

            var status: Int? {
                get {
                    lock.lock()
                    defer { lock.unlock() }
                    return value
                }
                set {
                    lock.lock()
                    defer { lock.unlock() }
                    value = newValue
                }
            }
        }

        @TaskLocal static var probe: Probe?

        /// Set by a widget provider around one fan-out: `InstallFanout` then
        /// records each host's outcome here. Child tasks inherit it.
        @TaskLocal static var outcomes: Outcomes?

        /// Measures a timeline fetch of `covered` and appends its lines: the
        /// App Group cache is read BEFORE `fetch` runs, so `cache=` says what
        /// the widget had to fall back on.
        static func measure<T>(
            kind: String, saved: [Install], covered: [Install], client: BurrowAPIClient, cached: (String) -> Bool,
            to url: URL? = WidgetTrace.fileURL, _ fetch: () async -> T
        ) async -> T {
            let hits = Set(covered.map(\.host).filter(cached))
            let outcomes = Outcomes()
            let value = await $outcomes.withValue(outcomes) { await fetch() }
            record(kind: kind, saved: saved, covered: covered, client: client, cacheHit: { hits.contains($0) }, outcomes: outcomes, to: url)
            return value
        }

        // MARK: The file

        /// `Library/Caches/widget-trace.log` in the App Group container.
        static var fileURL: URL? {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: InstallStore.appGroup)?
                .appendingPathComponent("Library/Caches", isDirectory: true)
                .appendingPathComponent(fileName)
        }

        /// The container exists for this process (the entitlement is honoured).
        static var appGroupReachable: Bool {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: InstallStore.appGroup) != nil
        }

        /// Appends `lines` to the file at `url`, keeping the newest `maxLines`.
        static func append(_ lines: [Line], at date: Date = Date(), to url: URL? = WidgetTrace.fileURL) {
            guard let url, !lines.isEmpty else { return }
            let existing = (try? String(contentsOf: url, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            let all = (existing + lines.map { $0.render(at: date) }).suffix(maxLines)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? (all.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }

        /// Builds and appends one fetch's lines.
        static func record(
            kind: String, saved: [Install], covered: [Install], client: BurrowAPIClient, cacheHit: (String) -> Bool, outcomes: Outcomes,
            to url: URL? = WidgetTrace.fileURL
        ) {
            append(
                lines(
                    kind: kind, appGroupReadable: url != nil, saved: saved, covered: covered, signedIn: { client.isSignedIn(host: $0) },
                    cacheHit: cacheHit, outcomes: outcomes.all),
                to: url)
        }

        static func timestamp(_ date: Date) -> String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.string(from: date)
        }
    }
#endif
