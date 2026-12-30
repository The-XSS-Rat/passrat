import Darwin
import Foundation

/// Runs one command with secrets in its environment, and takes them out of its output.
///
/// The person approves the command, because a command can do anything with what it gets. Taking values out of
/// the output stops accidents, not a command that means to give them away: it could send them off, write
/// them to a file or change their shape first.
public struct Command: Equatable, Hashable {
    /// The full path of the program, with links followed.
    public let program: String
    public let arguments: [String]
    public let folder: String
    public let path: String

    public enum Problem: LocalizedError, Equatable {
        case noFolder, notFound(String), tooLong
        public var errorDescription: String? {
            switch self {
            case .noFolder: return "The folder to run in doesn't exist."
            case .notFound(let name): return "The program \(name) was not found."
            case .tooLong: return "The command is too long to show for approval. Put it in a script file."
            }
        }
    }

    public init(_ words: [String], folder: String, path: String) throws {
        var isFolder: ObjCBool = false
        guard folder.hasPrefix("/"), FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else { throw Problem.noFolder }
        guard let name = words.first, !name.isEmpty else { throw Problem.notFound("") }
        guard words.reduce(0, { $0 + $1.count + 1 }) <= 4000, words.allSatisfy({ !$0.contains("\0") }) else { throw Problem.tooLong }
        self.folder = URL(fileURLWithPath: folder).standardizedFileURL.path
        self.path = path.isEmpty ? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" : path
        let options = name.contains("/") ? [name.hasPrefix("/") ? name : self.folder + "/" + name]
            : self.path.split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/\(name)" }
        guard let found = options.first(where: { option in
            var isFolder: ObjCBool = false
            return FileManager.default.isExecutableFile(atPath: option) && FileManager.default.fileExists(atPath: option, isDirectory: &isFolder) && !isFolder.boolValue
        }) else { throw Problem.notFound(String(name.prefix(200))) }
        // Not resolved further: tools such as npm look at the name they were started with.
        program = URL(fileURLWithPath: found).standardizedFileURL.path
        arguments = Array(words.dropFirst())
    }

    /// The command as the person sees it. Invisible and reordering characters are written out.
    public var shown: String {
        ([program] + arguments).map { word in
            let safe = word.unicodeScalars.map { scalar -> String in
                if scalar == "\n" { return "\\n" }
                return Vault.isShowable(String(scalar)) ? String(scalar) : "\\u{\(String(scalar.value, radix: 16))}"
            }.joined()
            let plain = safe == word && !word.isEmpty && word.range(of: "^[A-Za-z0-9_./:=@%+,-]+$", options: .regularExpression) != nil
            return plain ? safe : "'" + safe.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}

public enum Runner {
    public struct Result: Equatable { public let status: Int32; public let output: String; public let timedOut: Bool }
    static let mostOutput = 200_000
    /// Names that would change which code runs instead of being read by it.
    public static func isAllowed(_ name: String) -> Bool { !blocked.contains(name) && !["DYLD_", "LD_", "GIT_CONFIG"].contains { name.hasPrefix($0) } }
    private static let blocked: Set<String> = [
        "PATH", "HOME", "SHELL", "USER", "TMPDIR", "IFS", "ENV", "BASH_ENV", "ZDOTDIR", "PROMPT_COMMAND", "EDITOR", "VISUAL", "PAGER", "SSH_ASKPASS",
        "NODE_OPTIONS", "NODE_PATH", "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP", "PERL5OPT", "PERL5LIB", "RUBYOPT", "RUBYLIB",
        "JAVA_TOOL_OPTIONS", "JDK_JAVA_OPTIONS", "_JAVA_OPTIONS", "GIT_SSH", "GIT_SSH_COMMAND", "GIT_ASKPASS", "GIT_EDITOR", "GIT_PAGER", "GIT_EXTERNAL_DIFF", "GIT_EXEC_PATH",
    ]

    public static func run(_ command: Command, secrets: [String: String], timeout: TimeInterval) throws -> Result {
        try run(command, secrets: secrets, timeout: timeout, disclaimer: "responsibility_spawnattrs_setdisclaim")
    }

    /// `disclaimer` is the function of macOS that `disclaim` needs. Tests name one that doesn't exist.
    static func run(_ command: Command, secrets: [String: String], timeout: TimeInterval, disclaimer: String) throws -> Result {
        let own = ProcessInfo.processInfo.environment
        var environment = ["PATH": command.path, "HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8", "PWD": command.folder]
        for name in ["USER", "LOGNAME", "SHELL", "TMPDIR"] { environment[name] = own[name] }
        environment.merge(secrets.filter { isAllowed($0.key) }) { $1 }

        var actions: posix_spawn_file_actions_t?, settings: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&settings)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&settings) }
        try disclaim(&settings, with: disclaimer)
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw POSIXError(.EMFILE) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, ends[1], 1)
        posix_spawn_file_actions_adddup2(&actions, ends[1], 2)
        posix_spawn_file_actions_addchdir_np(&actions, command.folder)
        posix_spawnattr_setflags(&settings, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var words = ([command.program] + command.arguments).map { strdup($0) } + [nil]
        var pairs = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        var pid = pid_t()
        let started = posix_spawn(&pid, command.program, &actions, &settings, &words, &pairs)
        words.forEach { free($0) }
        for pair in pairs { if let pair { memset_s(pair, strlen(pair), 0, strlen(pair)); free(pair) } }
        close(ends[1])
        guard started == 0 else { close(ends[0]); throw POSIXError(POSIXErrorCode(rawValue: started) ?? .ENOEXEC) }

        var output = Data(), status: Int32 = 0, ended = false, timedOut = false, chunk = [UInt8](repeating: 0, count: 65536)
        let end = Date().addingTimeInterval(timeout)
        _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
        while true {
            var wait = pollfd(fd: ends[0], events: Int16(POLLIN), revents: 0)
            poll(&wait, 1, 100)
            var count = 0, closed = false
            repeat {
                count = read(ends[0], &chunk, chunk.count)
                if count == 0 { closed = true }
                // Keeps reading past the limit, so the command isn't stuck on a full pipe.
                if count > 0, output.count < mostOutput * 4 { output.append(contentsOf: chunk[0..<count]) }
            } while count > 0
            if !ended, waitpid(pid, &status, WNOHANG) == pid { ended = true; kill(-pid, SIGKILL) } // also anything it left running
            if ended && (closed || count < 0) { break }
            if closed && !ended { usleep(20_000) }
            if !ended, Date() > end {
                timedOut = true
                kill(-pid, SIGKILL)
                waitpid(pid, &status, 0)
                ended = true
            }
        }
        close(ends[0])
        let code = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        // Where reading stopped, half a value could be left that no longer looks like one.
        if output.count >= mostOutput * 4 { output.removeLast(min(output.count, 4 * (secrets.values.map(\.utf8.count).max() ?? 0))) }
        var text = hide(Array(secrets.values), in: String(decoding: output, as: UTF8.self))
        if text.count > mostOutput { text = String(text.prefix(mostOutput / 2)) + "\n[… left out …]\n" + String(text.suffix(mostOutput / 2)) }
        return Result(status: code, output: text, timedOut: timedOut)
    }

    /// Without this the command would inherit PassRat's own permissions, such as filling in other apps. When it can't be done, nothing runs.
    private static func disclaim(_ settings: inout posix_spawnattr_t?, with name: String) throws {
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name), unsafeBitCast(symbol, to: Disclaim.self)(&settings, 1) == 0 else { throw POSIXError(.ENOTSUP) }
    }

    /// Takes values out of text, also the way they look in base64, a web address, JSON or hex.
    public static func hide(_ values: [String], in text: String) -> String {
        var looks: Set<String> = []
        for value in values {
            let data = Data(value.utf8), hex = data.map { String(format: "%02x", $0) }.joined()
            looks.formUnion([value, data.base64EncodedString(), Data((value + "\n").utf8).base64EncodedString(), hex, hex.uppercased()])
            looks.insert(data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: ""))
            for allowed in [CharacterSet.urlQueryAllowed, .urlHostAllowed, CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")] {
                if let escaped = value.addingPercentEncoding(withAllowedCharacters: allowed) { looks.insert(escaped) }
            }
            if let json = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) { looks.insert(String(String(decoding: json, as: UTF8.self).dropFirst().dropLast())) }
            if let json = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]) { looks.insert(String(String(decoding: json, as: UTF8.self).dropFirst().dropLast())) }
            // A key of several lines can come out one line at a time.
            looks.formUnion(value.split(whereSeparator: \.isNewline).map(String.init).filter { $0.count >= 12 })
        }
        var out = text
        for look in looks.sorted(by: { ($0.count, $0) > ($1.count, $1) }) where look.count >= 4 { out = out.replacingOccurrences(of: look, with: "[hidden]", options: .literal) }
        return out
    }
}
