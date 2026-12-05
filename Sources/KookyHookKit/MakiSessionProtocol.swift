import Foundation

/// Maki's on-disk session files: line 1 of every `sessions/<id>.jsonl` is a
/// header carrying the directory the session started in. `-r <id>` finds the
/// file by name; the header cwd is where a restored tab should start. Shared
/// by the wrapper's probe and the session store so the format has one reader.
public struct MakiSessionLookup: Sendable {
    /// `<state>/sessions` dirs worth reading, most specific first.
    public let sessionDirs: [String]

    public init(sessionDirs: [String]) {
        self.sessionDirs = sessionDirs
    }

    /// Maki's default plus this machine's `MAKI_STATE_DIR` override, which
    /// maki honours — a user who sets it keeps every session there.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> MakiSessionLookup {
        var dirs = ["~/.local/state/maki/sessions"]
        if let override = environment["MAKI_STATE_DIR"], !override.isEmpty {
            dirs.insert("\(override)/sessions", at: 0)
        }
        return MakiSessionLookup(sessionDirs: dirs.compactMap(standardizedPath))
    }

    /// The directory `sessionId` started in, else the launch's own directory.
    /// One file read: the header of that session. A missing or unnamed id
    /// does not scan the sessions directory.
    public func cwd(for sessionId: String, in requestedCwd: String) -> String? {
        if !sessionId.isEmpty, let recorded = Self.cwd(ofSession: sessionId, in: sessionDirs) {
            return recorded
        }
        return Self.standardizedPath(requestedCwd)
    }

    static func standardizedPath(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    /// `header {"t":"header", …, "id", "cwd"}` is line 1 of every session
    /// file, so one bounded read answers "which directory did this start in".
    public static func cwd(ofSession id: String, in sessionDirs: [String]) -> String? {
        guard isSessionId(id) else { return nil }
        for dir in sessionDirs {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(id).jsonl")
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 4096), !data.isEmpty else { continue }
            let firstLine = data.prefix { $0 != UInt8(ascii: "\n") }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(firstLine))) as? [String: Any],
                  let cwd = object["cwd"] as? String, cwd.hasPrefix("/")
            else { continue }
            return cwd
        }
        return nil
    }

    /// Maki ids are URL-safe alphanumerics; anything else is not a filename
    /// this code opens.
    public static func isSessionId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}

