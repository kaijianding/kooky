import Foundation
import KookyHookKit

/// Maki's session files, as the session store reads them: one flat directory
/// of `<id>.jsonl` transcripts, each led by a header naming the directory it
/// started in.
extension AgentSessionScanner {
    /// Maki's sessions dir: `$MAKI_STATE_DIR/sessions` when set, else
    /// `~/.local/state/maki/sessions`.
    static let makiSessionsRoot: @Sendable () -> URL = {
        let paths = MakiSessionLookup.standard().sessionDirs
        return URL(fileURLWithPath: paths[0], isDirectory: true)
    }

    /// Maki's store is one flat directory (its own `session list --global`), not
    /// a per-project tree, so the reader takes the directory itself. Line 1 is a
    /// header `{t:"header", v, id, model, cwd, created_at}`; the first real ask
    /// is the first `t:"msg"` record whose `d.role` is `user`. A record whose
    /// header `cwd` is missing is a live session that was killed before it ever
    /// saved — nothing to reopen, and nothing to resume.
    static func collectMaki(root: URL) -> [AgentSessionRecord] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return [] }
        let sessions = files.compactMap { file -> (item: URL, mtime: Date)? in
            guard file.pathExtension == "jsonl",
                  MakiSessionLookup.isSessionId(file.deletingPathExtension().lastPathComponent),
                  let mtime = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { return nil }
            return (file, mtime)
        }
        return scanStore(files: sessions, parse: makiRecord)
    }

    static func makiRecord(file: URL, mtime: Date) -> AgentSessionRecord? {
        var conversationId: String?
        var cwd: String?
        var createdAt: Date?
        var metaTitle: String?
        var firstAsk: String?
        for line in headLines(of: file) {
            // Once the header and maki's own title are in, nothing can change
            // the record — stop before the conversation body dominates the read.
            if conversationId != nil, metaTitle != nil { break }
            guard let object = jsonObject(line) else { continue }
            switch object["t"] as? String {
            case "header":
                conversationId = object["id"] as? String
                cwd = object["cwd"] as? String
                if let seconds = object["created_at"] as? Double {
                    createdAt = Date(timeIntervalSince1970: seconds)
                }
            case "meta":
                if let name = object["title"] as? String, !name.isEmpty { metaTitle = name }
            case "msg":
                guard firstAsk == nil,
                      let body = object["d"] as? [String: Any],
                      body["role"] as? String == "user"
                else { break }
                firstAsk = displayableUserText(messageContent(body["content"]))
            default:
                break
            }
        }
        guard let conversationId, !conversationId.isEmpty, let cwd, !cwd.isEmpty else { return nil }
        return AgentSessionRecord(
            agentId: AgentTemplate.maki.id,
            conversationId: conversationId,
            title: cleanedTitle(metaTitle ?? firstAsk ?? ""),
            cwd: URL(fileURLWithPath: cwd),
            lastActivity: mtime,
            createdAt: createdAt ?? creationDate(of: file),
            sourceURL: file
        )
    }
}