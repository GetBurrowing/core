import Foundation

/// Carries App Group values across the key rename in 501098412 (task
/// 01a21e75 plan v2 stage 2): the widget feed cache and three Voice keys
/// moved from `suite.*` to `burrow.*`, so what a build-23 app wrote was
/// invisible to the newer extension until its next successful fetch.
///
/// Runs once, from the app's launch and from each widget provider's first
/// timeline, whichever comes first; both may race, and every step is safe to
/// repeat. For each old key with a value:
///
/// - the value is copied to its `burrow.*` key only when that key is absent
///   (a value the newer build already wrote wins);
/// - the old key is removed only once the new key reads back a value, so a
///   failed write never loses the data.
///
/// `burrow.appgroup.migrated.v1` stops it re-running. The install list,
/// counts and unread keys (`suite.installs.v1`, `suite.counts.v1.*`,
/// `suite.unread.v1.*`) were never renamed and are not touched.
enum AppGroupKeyMigration {
    static let flagKey = "burrow.appgroup.migrated.v1"

    /// Exact keys: old to new.
    static let renamedKeys: [(old: String, new: String)] = [
        ("suite.voice.partner.v1", "burrow.voice.partner.v1"),
        ("suite.voice.autostart.v1", "burrow.voice.autostart.v1"),
        ("suite.voice.listening.v1", "burrow.voice.listening.v1"),
    ]

    /// Per-host keys: old prefix to new prefix, the host suffix kept.
    static let renamedPrefixes: [(old: String, new: String)] = [
        ("suite.widgetfeed.v1.", "burrow.widgetfeed.v1.")
    ]

    /// Moves the old keys once. Returns how many values were copied.
    @discardableResult
    static func run(defaults: UserDefaults? = UserDefaults(suiteName: InstallStore.appGroup)) -> Int {
        guard let defaults, !defaults.bool(forKey: flagKey) else { return 0 }
        let stored = defaults.dictionaryRepresentation().keys
        var pairs = renamedKeys
        for (old, new) in renamedPrefixes {
            for key in stored where key.hasPrefix(old) && key.count > old.count {
                pairs.append((key, new + key.dropFirst(old.count)))
            }
        }
        var moved = 0
        var complete = true
        for (old, new) in pairs {
            guard let value = defaults.object(forKey: old) else { continue }
            if defaults.object(forKey: new) == nil {
                defaults.set(value, forKey: new)
                guard defaults.object(forKey: new) != nil else {
                    // The write did not land: keep the old key for the next run.
                    complete = false
                    continue
                }
                moved += 1
            }
            defaults.removeObject(forKey: old)
        }
        if complete { defaults.set(true, forKey: flagKey) }
        return moved
    }
}
