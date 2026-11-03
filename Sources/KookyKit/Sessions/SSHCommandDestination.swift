import Foundation

/// Reads the `[user@]host` out of an `ssh` command line.
///
/// A manually typed `ssh` names its destination only to the *local* shell, and
/// most remote shells never report an OSC title back (a stock bash prompt
/// sends none), so without this the tab keeps the name of the directory the
/// connection was started from. The command text comes from the zsh/fish
/// preexec hook, which reports it when the command STARTS — i.e. exactly when
/// the connection is about to replace the shell's foreground (`CommandMarker`).
///
/// Lives apart from `CommandMarker` (wire format) and from the ssh wrapper's
/// `RemoteLoginMarker` (connection lifetime): this is pure argv reading, so it
/// can be unit-tested without a shell.
enum SSHCommandDestination {
    /// Binaries whose argv carries an ssh destination. `kooky-ssh` is kooky's
    /// own wrapper — same grammar, but it is what SSH-workspace tabs run.
    private static let sshBinaries: Set<String> = ["ssh", "kooky-ssh"]

    /// Single-letter options that CONSUME the next argv entry. `-l` takes one
    /// too but is read into `user` instead of skipped, so it is handled apart.
    private static let valueOptions: Set<Character> = [
        "b", "c", "D", "E", "e", "F", "I", "i", "J", "L", "m",
        "O", "o", "p", "Q", "R", "S", "W", "w",
    ]

    /// Shell words that can precede the real command without changing which
    /// binary runs (`command ssh …`, `FOO=1 ssh …`).
    private static let dispatchPrefixes: Set<String> = [
        "command", "builtin", "exec", "nohup", "time",
    ]

    /// Returns the destination (`user@host` when a user was named, else bare
    /// `host`), or nil when the line is not an ssh invocation that names one
    /// (`ssh`, `ssh -V`, `echo ssh host`, …).
    ///
    /// No port: `remoteHost` is an identity, not an address — Session Info's
    /// label already appends the workspace's port, and folding `:2222` into the
    /// identity would make one host read as several.
    static func parse(_ commandLine: String) -> String? {
        var words = tokenize(commandLine)
        while let first = words.first, isDispatchPrefix(first) { words.removeFirst() }
        guard let executable = words.first else { return nil }
        let name = (executable as NSString).lastPathComponent.lowercased()
        guard sshBinaries.contains(name) else { return nil }

        var user: String?
        var index = 1
        while index < words.count {
            let word = words[index]
            if word == "--" {
                index += 1
                break
            }
            guard word.hasPrefix("-"), word.count > 1 else { break }
            // Flags only; the first non-flag word is the destination.
            let flags = Array(word.dropFirst())
            if flags.count == 1 {
                if flags[0] == "l" {
                    user = words[safe: index + 1]
                    index += 2
                } else if valueOptions.contains(flags[0]) {
                    index += 2
                } else {
                    index += 1
                }
            } else if flags.first == "l" {
                // Inline user: `-luser` (a bare `-l user` is the single-flag case).
                user = String(flags.dropFirst())
                index += 1
            } else if let first = flags.first, valueOptions.contains(first) {
                // Inline value: `-p2222`, `-oStrictHostKey=y`.
                index += 1
            } else if let last = flags.last, valueOptions.contains(last) {
                // Clustered booleans ending in a value option: `-64o Foo`.
                index += 2
            } else {
                index += 1
            }
        }
        guard index < words.count else { return nil }
        return normalize(words[index], user: user)
    }

    /// `ssh://user@host:22/path` → `user@host`; a bare `host` gains `user@`
    /// only when `-l` named one.
    private static func normalize(_ raw: String, user: String?) -> String? {
        var destination = raw
        if destination.lowercased().hasPrefix("ssh://") {
            destination = String(destination.dropFirst("ssh://".count))
            if let separator = destination.firstIndex(where: { $0 == "/" || $0 == "?" }) {
                destination = String(destination[destination.startIndex..<separator])
            }
            if let colon = destination.lastIndex(of: ":"),
               destination[destination.index(after: colon)...].allSatisfy(\.isNumber),
               !destination[destination.startIndex..<colon].contains("]") {
                destination = String(destination[destination.startIndex..<colon])
            }
        }
        guard !destination.isEmpty, !destination.hasPrefix("-") else { return nil }
        guard let user, !user.isEmpty, !destination.contains("@") else { return destination }
        return "\(user)@\(destination)"
    }

    private static func isDispatchPrefix(_ word: String) -> Bool {
        if dispatchPrefixes.contains(word) { return true }
        // `FOO=bar` / `PATH=$PATH:…` assignment prefix.
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        let name = word[word.startIndex..<equals]
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// Splits on unquoted whitespace and drops the quotes themselves. No
    /// escape handling: an ssh destination carrying a backslash is not a thing
    /// a caller can act on anyway — the token would simply keep it.
    private static func tokenize(_ commandLine: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var started = false
        for character in commandLine {
            if let active = quote {
                if character == active {
                    quote = nil
                } else {
                    current.append(character)
                }
                continue
            }
            switch character {
            case "\"", "'":
                quote = character
                started = true
            case " ", "\t":
                if started {
                    words.append(current)
                    current = ""
                    started = false
                }
            default:
                current.append(character)
                started = true
            }
        }
        if started { words.append(current) }
        return words
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
