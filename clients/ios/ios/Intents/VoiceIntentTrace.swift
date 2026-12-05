#if DEBUG
    import Foundation

    /// Debug builds ONLY (task 01a21e75 plan v2 stage 3): every `voice.*`
    /// IntentLog step (`voice.perform`, `voice.send`, `voice.cancel`,
    /// `voice.open`) is also appended to `Library/Caches/voice-intent-trace.log`
    /// in the App Group container, with the pid. Whichever process ran the
    /// intent (the app, or the widget extension), the line lands in ONE file
    /// that a device build can hand over with
    /// `xcrun devicectl device copy from --domain-type appGroupDataContainer`.
    ///
    ///     2026-12-01T16:00:00Z pid=812 step=voice.perform process=app hook=true agent=last
    ///
    /// Those steps carry ids and states only (`IntentLog.step` takes constants
    /// and counts): never what was said, the reply, a host or a name. Any
    /// other IntentLog line is refused here. The whole file, and its one call
    /// site in `IntentTrace.append`, is inside `#if DEBUG`, so a Release build
    /// compiles none of it.
    enum VoiceIntentTrace {
        static let fileName = "voice-intent-trace.log"
        static let maxLines = 200

        /// Only the Voice intents' steps.
        static func accepts(_ line: String) -> Bool { line.hasPrefix("step=voice.") }

        /// `Library/Caches/voice-intent-trace.log` in the App Group container.
        static var fileURL: URL? {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: InstallStore.appGroup)?
                .appendingPathComponent("Library/Caches", isDirectory: true)
                .appendingPathComponent(fileName)
        }

        /// Appends `line` when it is a Voice step, keeping the newest `maxLines`.
        static func append(
            _ line: String, at date: Date = Date(), pid: Int32 = ProcessInfo.processInfo.processIdentifier,
            to url: URL? = VoiceIntentTrace.fileURL
        ) {
            guard accepts(line), let url else { return }
            let existing = (try? String(contentsOf: url, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            let all = (existing + ["\(WidgetTrace.timestamp(date)) pid=\(pid) \(line)"]).suffix(maxLines)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? (all.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }
#endif
