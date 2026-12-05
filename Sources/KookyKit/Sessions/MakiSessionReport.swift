import Foundation
import KookyHookKit

/// What maki leaves behind for a surface while it runs, and what a tab's own
/// lifecycle does with it.
///
/// Maki is the one agent kooky cannot instrument: its Lua sandbox has no
/// environment access, no exit hook, and no process launcher the sandbox keeps
/// alive. So the module kooky installs inside maki
/// (`KookyShellIntegration.makiModuleScript`) writes two per-surface report
/// files instead of pinging a hook, and `MakiSessionMonitor` follows both:
///
///     <app support>/kooky/maki/<surface-id>            `<session>`
///     <app support>/kooky/maki/<surface-id>.state      `<status>`
///
/// Each file is one line, rewritten whenever the value changes. The id lands
/// on the tab through `applyConversationId`; the status through
/// `applyMakiStatus`, in maki's own words (`working`, `idle`,
/// `needs_input`), which is what every other agent's hook reports.
enum MakiSessionReport {
    static let pollInterval: Duration = .seconds(2)

    /// The status file beside an id's report. A separate file because maki
    /// rewrites the two independently: a turn can start while the session
    /// header names no title yet, and a title can change with no turn.
    static func statePath(forReportPath path: String) -> String { path + ".state" }

    /// The last line of `url`, when it is one word maki's own module wrote.
    /// Nil while maki has written nothing yet.
    static func read(at url: URL, accepting: (String) -> Bool) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .reversed()
            .lazy
            .map(String.init)
            .first(where: accepting)
    }

    /// `<session>`: maki's own id shape. Anything else is not a report.
    static func readSession(at url: URL) -> String? {
        read(at: url) { MakiSessionLookup.isSessionId($0) }
    }

    /// `<status>`: the token `SessionStatusChanged` carries. A closed set, so
    /// a line this module did not write can never move a tab's dot.
    static func readStatus(at url: URL) -> MakiStatus? {
        read(at: url) { MakiStatus(rawValue: $0) != nil }.flatMap(MakiStatus.init(rawValue:))
    }
}

/// Maki's live session status, as its own module reports it. The names are
/// maki's (`working`, `idle`, `needs_input`); mapping them onto kooky's
/// activity states is `MakiStatus.activityState`.
enum MakiStatus: String, Sendable {
    case working, idle, needs_input

    /// The activity state this status moves the tab to, or nil for a status
    /// that leaves it where it is. `working` is left out on purpose: maki
    /// counts background tasks in other tabs and its mailbox backlog as
    /// working, so a quiet session can report it forever (see
    /// `WorkspaceStore.applyMakiStatus`).
    var activityState: SessionActivityState? {
        switch self {
        case .working: return nil
        case .idle: return .idle
        case .needs_input: return .attention
        }
    }
}
