import Foundation

/// The name a widget row, header or control shows for an install (task
/// 01a21e75 stage 3; canvas 01a21e80 "All installs"; revised by task
/// 01a23870, canvas 01a23874 "Naming installs").
///
/// Nil while only one install is signed in: with no choice there is no
/// label. Otherwise the install's own name, and when it has none yet,
/// "Install <n>" by its position in the saved list.
///
/// Two installs never wear the same label (canvas 01a23874): when two or
/// more installs share a display name, each of THOSE is labelled by its
/// host instead, using the leftmost host label at which every colliding
/// host differs (`app.one.example.test` / `app.two.example.test` give `one`
/// / `two`; a shared leading `burrow` is skipped). If no single position
/// tells them all apart, or they differ only in the last label (the
/// top-level domain), the full host. Never an ellipsis; lower case as the
/// host is written. `Install` holds no shorter distinguishing field (only
/// `host` and `name`), so the host is the source.
enum InstallLabel {
    /// `host`'s label among `installs`, given the hosts holding a bearer.
    static func label(for host: String, installs: [Install], signedIn: Set<String>) -> String? {
        let signedInCount = installs.filter { signedIn.contains($0.host) }.count
        guard signedInCount > 1 else { return nil }
        return name(for: host, installs: installs, signedIn: signedIn)
    }

    /// The label regardless of how many installs are signed in: for a
    /// pinned widget or a failure line, which always names its install.
    /// Collisions are judged among the `signedIn` installs (all of
    /// `installs` when nil), so the label flips back to the display name
    /// when the other same-named install signs out.
    static func name(for host: String, installs: [Install], signedIn: Set<String>? = nil) -> String {
        guard let index = installs.firstIndex(where: { $0.host == host }) else { return "Install" }
        guard let own = displayName(installs[index]) else { return "Install \(index + 1)" }
        let considered = installs.filter { $0.host == host || signedIn?.contains($0.host) ?? true }
        let colliders = considered.filter { displayName($0) == own }.map(\.host)
        guard colliders.count > 1 else { return own }
        return hostLabel(for: host, among: colliders)
    }

    /// `host`'s distinguishing part among `hosts` (which include it): the
    /// leftmost label position at which every host differs, never the last
    /// label; else the whole host.
    static func hostLabel(for host: String, among hosts: [String]) -> String {
        let split = hosts.map { $0.lowercased().split(separator: ".").map(String.init) }
        let whole = host.lowercased()
        guard let own = split.first(where: { $0.joined(separator: ".") == whole }) else { return whole }
        let shortest = split.map(\.count).min() ?? 0
        // Every position but the last label of the shortest host.
        for position in 0..<max(0, shortest - 1) {
            let labels = split.map { $0[position] }
            if Set(labels).count == labels.count { return own[position] }
        }
        return whole
    }

    private static func displayName(_ install: Install) -> String? {
        guard let name = install.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name != install.host else { return nil }
        return name
    }

    /// "2 installs": the small widgets' line under a summed count.
    static func count(_ n: Int) -> String { n == 1 ? "1 install" : "\(n) installs" }
}
