import XCTest
import KookyHookKit

final class ShellCommandProtocolTests: XCTestCase {
    func testCommandNormalizationRejectsControlsAndOversizedUTF8() {
        XCTAssertEqual(KookyHookKit.normalizedShellCommand("git switch '中文'\r"), "git switch '中文'")
        for command in ["", "\r", "nvm use v22\nexit", "nvm\0use", "\u{1B}evil", String(repeating: "a", count: 4097), String(repeating: "中", count: 1366)] {
            XCTAssertNil(KookyHookKit.normalizedShellCommand(command))
        }
    }

    func testRequestCarriesSessionAndShellIdentity() throws {
        let id = UUID()
        let request = KookyShellCommandRequest(surface: id, shellPID: 123)
        let line = try XCTUnwrap(KookyCLIProtocol.encodeLine(request))
        let decoded = try XCTUnwrap(KookyCLIProtocol.decodeLine(KookyShellCommandRequest.self, from: line))
        XCTAssertEqual(decoded.kind, "shellCommand")
        XCTAssertEqual(decoded.surface, id)
        XCTAssertEqual(decoded.shellPID, 123)
    }
}

final class MakiSessionProtocolTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kooky-maki-sessions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    @discardableResult
    private func writeSession(_ id: String, cwd: String, in dir: URL, mtime: Date? = nil) throws -> URL {
        let url = dir.appendingPathComponent("\(id).jsonl")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let header = #"{"t":"header","v":2,"id":"\#(id)","cwd":"\#(cwd)","created_at":1}"#
        try (header + "\n").write(to: url, atomically: true, encoding: .utf8)
        if let mtime { try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path) }
        return url
    }

    /// A restored tab relaunches with the id kooky recorded, from whatever cwd
    /// the tab is in now — the wrapper needs the directory the session STARTED
    /// in, because that is what maki's `-r <id>` resolves against.
    func testLookupFindsTheDirectoryASessionStartedIn() throws {
        let dir = tempDir.appendingPathComponent("sessions")
        try writeSession("CdgGFfu3Fm1GHyA8Y74XV", cwd: "/tmp/proj", in: dir)
        let lookup = MakiSessionLookup(sessionDirs: [dir.path])
        XCTAssertEqual(lookup.cwd(for: "CdgGFfu3Fm1GHyA8Y74XV", in: "/tmp/elsewhere"), "/tmp/proj")
    }

    func testLookupFallsBackToRequestedCwdForUnknownId() throws {
        let dir = tempDir.appendingPathComponent("sessions")
        try writeSession("CdgGFfu3Fm1GHyA8Y74XV", cwd: "/tmp/proj", in: dir)
        let lookup = MakiSessionLookup(sessionDirs: [dir.path])
        XCTAssertEqual(lookup.cwd(for: "Unrecorded1", in: "/tmp/fresh"), "/tmp/fresh")
        // An id that is not a filename shape is never opened.
        XCTAssertEqual(lookup.cwd(for: "../../etc/passwd", in: "/tmp/fresh"), "/tmp/fresh")
    }

    func testStandardLookupHonoursMakiStateDir() {
        let lookup = MakiSessionLookup.standard(environment: ["MAKI_STATE_DIR": "/tmp/maki-state"])
        XCTAssertEqual(lookup.sessionDirs.first, "/tmp/maki-state/sessions")
        XCTAssertEqual(
            MakiSessionLookup.standard(environment: [:]).sessionDirs,
            [NSHomeDirectory() + "/.local/state/maki/sessions"]
        )
    }

}
