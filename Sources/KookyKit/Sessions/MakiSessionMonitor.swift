import Foundation
import KookyHookKit

/// Follows the report files a maki launch rewrites as it runs — its session
/// id (`<session>`, see `MakiSessionReport`) and its live status
/// (`<status>`) — so a restart of kooky can reopen the conversation in place
/// and the tab carries maki's own activity dot.
///
/// Maki is the one agent that cannot report through a hook, so both arrive as
/// files. Every other agent's monitor follows a file too; this one diffs
/// content on a timer because maki rewrites, never appends, and gives no
/// signal when it does.
///
/// One watch per surface. `stop` before another `start` for the same surface,
/// which is what closing its tab does.
@MainActor
final class MakiSessionMonitor {
    struct Watch {
        let paths: MakiReportPaths
        var lastId: String?
        var lastStatus: MakiStatus?
        /// Maki writes both files on its first turn. Until then a missing
        /// file is retried at `MakiSessionReport.pollInterval`; after this
        /// many attempts the watch gives up, so a tab that never ran a turn
        /// costs nothing.
        var pollsLeft: Int
        var loop: Task<Void, Never>?
    }

    /// Where one surface's id and status land.
    struct MakiReportPaths {
        let session: String
        let status: String

        static func standard(sessionId: UUID) -> MakiReportPaths {
            let session = KookyShellIntegration.makiReportPath(forSurfaceId: sessionId.uuidString)
            return MakiReportPaths(session: session, status: MakiSessionReport.statePath(forReportPath: session))
        }
    }

    private var watches: [UUID: Watch] = [:]

    /// The report this surface's watch reads, for a caller that wants it
    /// without waiting a poll out.
    func reportPath(sessionId: UUID) -> String? {
        watches[sessionId]?.paths.session
    }

    func start(
        sessionId: UUID,
        paths: MakiReportPaths = .standard(sessionId: UUID()),
        updateId: @MainActor @escaping (String) -> Void,
        updateStatus: @MainActor @escaping (MakiStatus) -> Void
    ) {
        stop(sessionId: sessionId)
        var watch = Watch(paths: paths, lastId: nil, lastStatus: nil, pollsLeft: 30, loop: nil)
        watch.loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: MakiSessionReport.pollInterval)
                guard let self, self.watches[sessionId]?.paths.session == paths.session else { return }
                self.poll(sessionId: sessionId, updateId: updateId, updateStatus: updateStatus)
                guard var current = self.watches[sessionId] else { return }
                current.pollsLeft -= 1
                if current.pollsLeft <= 0 { current.loop?.cancel() }
                self.watches[sessionId] = current
            }
        }
        watches[sessionId] = watch
        poll(sessionId: sessionId, updateId: updateId, updateStatus: updateStatus)
    }

    /// One read of both files now, for a caller that cannot wait a poll out
    /// (tests) or knows they just changed. A file whose value did not move
    /// costs one read and no update.
    func poll(
        sessionId: UUID,
        updateId: @MainActor (String) -> Void,
        updateStatus: @MainActor (MakiStatus) -> Void
    ) {
        guard let watch = watches[sessionId] else { return }
        if let id = MakiSessionReport.readSession(at: URL(fileURLWithPath: watch.paths.session)),
           id != watch.lastId {
            watches[sessionId]?.lastId = id
            updateId(id)
        }
        if let status = MakiSessionReport.readStatus(at: URL(fileURLWithPath: watch.paths.status)),
           status != watch.lastStatus {
            watches[sessionId]?.lastStatus = status
            updateStatus(status)
        }
    }

    /// Stops following one surface. `removeReport` is what a close passes:
    /// only a maki launch writes these files, and leaving them would let a
    /// later one read an id it never opened. The paths are derived from the
    /// surface id, so they are deleted whether or not a watch was running.
    func stop(sessionId: UUID, removeReport: Bool = false) {
        watches.removeValue(forKey: sessionId)?.loop?.cancel()
        if removeReport {
            let paths = MakiReportPaths.standard(sessionId: sessionId)
            try? FileManager.default.removeItem(atPath: paths.session)
            try? FileManager.default.removeItem(atPath: paths.status)
        }
    }

    func stopAll() {
        for watch in watches.values { watch.loop?.cancel() }
        watches.removeAll()
    }

    /// Rewrites this surface's status file to `idle` and drops the value the
    /// watch already applied. The file is a lasting value, not an event: once
    /// `needs_input` is in it every poll re-raises `.attention` — on the next
    /// launch too — so acknowledging has to reach the file, not just the tab.
    /// maki's own next `needs_input` writes it again.
    func acknowledge(sessionId: UUID) {
        guard watches[sessionId] != nil else { return }
        let paths = MakiReportPaths.standard(sessionId: sessionId)
        guard MakiSessionReport.readStatus(at: URL(fileURLWithPath: paths.status)) != nil else { return }
        try? "idle".write(toFile: paths.status, atomically: true, encoding: .utf8)
        watches[sessionId]?.lastStatus = .idle
    }
}

/// The one place a maki tab's reports are followed: which surface reads which
/// files, for how long, and that both land on the tab through the same
/// `applyConversationId` / `applyHookEvent` every other agent uses.
extension WorkspaceStore {
    /// Maki's live status, from its own module (`MakiStatus`). Every other
    /// agent's dot moves through `applyHookEvent`; maki has no hook, so the
    /// mapped state lands here. Same `@Observable` guard as the hook path:
    /// a per-frame status rewrite on an unchanged state notifies nobody.
    ///
    /// `working` does not move the dot: maki's own definition of it also
    /// counts background tasks in other tabs and a mailbox backlog, so a
    /// session that answered and sits quiet keeps reporting `working` and the
    /// dot never went out. The bracket wrapper's `running`/`ended` already
    /// covers "maki is up"; only the states that need the user are taken from
    /// the module.
    func applyMakiStatus(_ status: MakiStatus, sessionId: UUID) {
        guard let session = hookSession(id: sessionId) else { return }
        guard session.agent.rosterId == AgentTemplate.maki.id else { return }
        guard let state = status.activityState else { return }
        // A question exists to pull the user to a tab they are not looking at.
        // One that arrives for the tab already open answers itself, same as
        // `setActivity` does for every hooked agent. maki's source is a file
        // the watch re-reads, so the answer has to reach the file too: left at
        // `needs_input`, the next poll would raise the `?` again.
        if state == .attention && isActive(session) {
            makiSessionMonitor.acknowledge(sessionId: session.id)
            if session.activityState != .idle { session.activityState = .idle }
            return
        }
        if session.activityState != state {
            session.activityState = state
            if state == .attention { onSessionAlert(session.id, .attention) }
        }
    }

    /// Starts a maki tab's watch with the tab (`wireSessionCallbacks`), so a
    /// value written before anyone looked is not missed.
    /// `teardownSessionMonitors` ends it with the tab.
    func startMakiSessionMonitorIfNeeded(for session: Session) {
        guard session.agent.rosterId == AgentTemplate.maki.id else { return }
        makiSessionMonitor.start(
            sessionId: session.id,
            paths: .standard(sessionId: session.id),
            updateId: { [weak self, weak session] id in
                guard let self, let session else { return }
                self.applyConversationId(id, to: session)
            },
            updateStatus: { [weak self] status in
                self?.applyMakiStatus(status, sessionId: session.id)
            }
        )
    }
}
