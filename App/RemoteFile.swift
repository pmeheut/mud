import CryptoKit
import Foundation

// MARK: - Address

/// A file on another machine: who to ask over SSH, and the path there.
nonisolated struct RemoteAddress: Hashable, Codable, Sendable {
    /// What `ssh` is given: a host, `user@host`, or a name from `~/.ssh/config`.
    var target: String
    var port: Int?
    /// Absolute, or starting with `~`.
    var path: String

    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    /// `target`, with the port when it isn't the usual one.
    var host: String { port.map { "\(target):\($0)" } ?? target }
    var display: String {
        port == nil ? "\(target):\(path)" : "ssh://\(host)\(path)"
    }

    /// Reads the usual spellings: `host:path`, `ssh://user@host:port/path`,
    /// Emacs's `/ssh:host:path`, and a bare absolute path, which is taken to be
    /// on `defaultHost`. Nil when there is no usable host in it.
    init?(_ string: String, defaultHost: String? = nil) {
        var text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        for quote in ["\"", "'", "`"]
        where text.count > 1 && text.hasPrefix(quote) && text.hasSuffix(quote) {
            text = String(text.dropFirst().dropLast())
        }
        for prefix in ["/ssh:", "/sftp:", "/scp:"] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }

        if let scheme = ["ssh://", "sftp://"].first(where: text.hasPrefix) {
            let rest = text.dropFirst(scheme.count)
            let slash = rest.firstIndex(of: "/") ?? rest.endIndex
            let rawPath = String(rest[slash...])
            let path = rawPath.removingPercentEncoding ?? rawPath
            self.init(host: String(rest[..<slash]),
                      path: path.hasPrefix("/~") ? String(path.dropFirst()) : path)
        } else if text.hasPrefix("/") || text.hasPrefix("~") {
            guard let defaultHost else { return nil }
            self.init(host: defaultHost, path: text)
        } else {
            guard let colon = text.firstIndex(of: ":") else { return nil }
            var path = String(text[text.index(after: colon)...])
            // As with scp, a relative path is relative to the home folder.
            if !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") {
                path = "~/" + path
            }
            self.init(host: String(text[..<colon]), path: path)
        }
    }

    /// `host` may end in `:port`.
    init?(host: String, path: String) {
        var target = host
        var port: Int?
        if let colon = host.lastIndex(of: ":") {
            guard let number = Int(host[host.index(after: colon)...]),
                  (1...65535).contains(number) else { return nil }
            port = number
            target = String(host[..<colon])
        }
        // Nothing here may reach ssh as an option, or a folder name as a path.
        let allowed = CharacterSet(charactersIn: "._-@%+\\").union(.alphanumerics)
        guard !target.isEmpty, !target.hasPrefix("-"), !target.hasPrefix("."),
              target.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        self.target = target
        self.port = port
        self.path = path.isEmpty ? "~/" : path
    }

    func with(path: String) -> RemoteAddress {
        var copy = self
        copy.path = path
        return copy
    }
}

// MARK: - Checksum

/// POSIX `cksum`: a CRC and a byte count, the one content check every Unix has
/// without installing anything. It tells whether a file is still the version we
/// last saw; it is not a defense against a forged one.
nonisolated enum Checksum {
    private static let table: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index) << 24) { crc, _ in
            crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1
        }
    }

    static func of(_ data: Data) -> String {
        var crc: UInt32 = 0
        func add(_ byte: UInt8) {
            crc = (crc << 8) ^ table[Int(UInt8(crc >> 24) ^ byte)]
        }
        data.forEach(add)
        var length = data.count
        while length > 0 {
            add(UInt8(length & 0xFF))
            length >>= 8
        }
        return "\(~crc) \(data.count)"
    }
}

// MARK: - Errors

nonisolated enum RemoteError: Error, Equatable, LocalizedError {
    /// ssh itself failed: unreachable, refused, or not let in.
    case connection(String)
    case notFound
    case isFolder
    case noPermission
    case tooLarge
    /// The file there is no longer the version we started from.
    case changed
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .connection(let detail):
            return detail.isEmpty ? "The connection failed." : detail
        case .notFound: return "There is no such file."
        case .isFolder: return "This is a folder."
        case .noPermission:
            return "Permission denied. On a Mac, a file in Desktop, Documents, or "
                + "Downloads also needs “Allow full disk access for remote users” "
                + "in Sharing > Remote Login there."
        case .tooLarge: return "The file is too large."
        case .changed: return "The file was changed on the other machine."
        case .failed(let detail):
            return detail.isEmpty ? "The other machine reported an error." : detail
        }
    }
}

// MARK: - Shell

/// Runs a `sh` script on the machine an address names. Tests run it here.
nonisolated protocol RemoteShell: Sendable {
    /// `interactive` allows a password or host-key dialog; without it a
    /// connection that needs one fails.
    func run(
        _ script: String, arguments: [String], input: Data?,
        on address: RemoteAddress, interactive: Bool
    ) async throws -> (status: Int32, output: Data, errors: String)
}

/// The system's `ssh`, so `~/.ssh/config`, keys, the agent, and known hosts all
/// apply as they do in Terminal.
nonisolated struct SSHShell: RemoteShell {
    /// Extra `ssh` arguments, for tests.
    var options: [String] = []

    func run(
        _ script: String, arguments: [String], input: Data?,
        on address: RemoteAddress, interactive: Bool
    ) async throws -> (status: Int32, output: Data, errors: String) {
        let support = try Self.supportFolder()
        var ssh = options + [
            "-T",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
            "-o", "NumberOfPasswordPrompts=1",
            "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no",
            "-o", "RemoteCommand=none", "-o", "LogLevel=ERROR",
            // One connection for all documents of a host: a check costs a
            // round trip, and a password is asked for once.
            "-o", "ControlMaster=auto", "-o", "ControlPersist=60",
            "-o", "ControlPath=\(Self.controlPath(for: address, in: support))",
        ]
        if !interactive { ssh += ["-o", "BatchMode=yes"] }
        if let port = address.port { ssh += ["-p", String(port)] }
        // The login shell there may not be a POSIX one, so it only starts `sh`.
        let command = (["sh", "-c", script, "mudedit"] + arguments)
            .map(Self.quoted).joined(separator: " ")
        ssh += ["--", address.target, command]

        var environment = ProcessInfo.processInfo.environment
        if interactive {
            environment["SSH_ASKPASS"] = try Self.askpass(in: support)
            environment["SSH_ASKPASS_REQUIRE"] = "force"
        }
        return try await Self.launch(
            "/usr/bin/ssh", ssh, input: input, environment: environment)
    }

    static func quoted(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Runs a program with files for its input and output. Not pipes: the
    /// shared connection stays running behind the first command and would hold
    /// a pipe's end open.
    static func launch(
        _ path: String, _ arguments: [String], input: Data?,
        environment: [String: String]? = nil
    ) async throws -> (status: Int32, output: Data, errors: String) {
        let files = FileManager.default
        let folder = files.temporaryDirectory
            .appendingPathComponent("remote-\(UUID().uuidString)")
        try files.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
        try (input ?? Data()).write(to: url("in"))
        try Data().write(to: url("out"))
        try Data().write(to: url("err"))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = try FileHandle(forReadingFrom: url("in"))
        process.standardOutput = try FileHandle(forWritingTo: url("out"))
        process.standardError = try FileHandle(forWritingTo: url("err"))
        let status: Int32 = try await withCheckedThrowingContinuation { done in
            process.terminationHandler = { done.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                done.resume(throwing: error)
            }
        }
        return (status, try Data(contentsOf: url("out")),
                String(decoding: try Data(contentsOf: url("err")), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// In the per-user temporary folder, whose path leaves room for the socket
    /// name: a Unix socket's path can't pass 104 bytes.
    private static func supportFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mudedit-ssh")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return folder
    }

    private static func controlPath(
        for address: RemoteAddress, in folder: URL
    ) -> String {
        let digest = SHA256.hash(data: Data(address.host.utf8))
        return folder.path + "/"
            + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// The program ssh runs to ask for a password, or whether to trust a host
    /// it hasn't met. What is typed goes to ssh and nowhere else.
    private static func askpass(in folder: URL) throws -> String {
        let url = folder.appendingPathComponent("askpass")
        try Data(askpassScript.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url.path
    }

    static let askpassScript = """
        #!/bin/sh
        [ "$SSH_ASKPASS_PROMPT" = none ] && exit 0
        exec /usr/bin/osascript - "$1" <<'END'
        on run argv
            set question to item 1 of argv
            if question contains "yes/no" then
                display dialog question with title "MudEdit" buttons {"Cancel", "Connect"} cancel button "Cancel"
                return "yes"
            end if
            set answer to display dialog question with title "MudEdit" default answer "" with hidden answer buttons {"Cancel", "OK"} default button "OK" cancel button "Cancel"
            return text returned of answer
        end run
        END
        """
}

// MARK: - Operations

/// What Mud does with a file on another machine. Each is one `sh` script using
/// only what POSIX systems have, so nothing has to be installed there.
///
/// A machine reached through the relay is asked for the same things there.
nonisolated struct RemoteFiles: Sendable {
    var shell: any RemoteShell
    var relay = RelayClient()

    struct Entry: Hashable, Sendable {
        let name: String
        let isFolder: Bool
    }

    /// Output starts after this line, past anything a login script prints.
    private static let marker = "--mudedit--\n"

    /// Sets `p` to the path in `$1`, with `~` expanded.
    private static let prelude = """
        unset CDPATH
        p=$1
        case $p in "~") p=$HOME;; "~/"*) p=$HOME/${p#"~/"};; esac

        """

    /// Whether a path sent back by the other machine is one `pwd -P` can give.
    /// It decides where the copy is written here, so a server mustn't be able
    /// to climb out with "..".
    static func isCanonical(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("\0")
            && !path.split(separator: "/").contains { $0 == ".." || $0 == "." }
    }

    /// Reads a file. Also returns the address with the path spelled out, so one
    /// file has one address however it was typed.
    func read(
        _ address: RemoteAddress, interactive: Bool
    ) async throws -> (address: RemoteAddress, data: Data) {
        if let machine = address.relayMachine {
            return (address, try await relay.read(address.path, on: machine))
        }
        let output = try await run("""
            [ -d "$p" ] && exit 71
            [ -e "$p" ] || exit 72
            [ -r "$p" ] || exit 73
            [ "$(wc -c < "$p")" -le 52428800 ] || exit 74
            b=${p##*/}
            case $p in */*) d=${p%/*};; *) d=.;; esac
            d=$(cd "${d:-/}" && pwd -P) || exit 73
            printf -- '--mudedit--\\n%s\\n' "${d%/}/$b"
            cat "$p" || exit 73
            """, [address.path], on: address, interactive: interactive)
        guard let end = output.firstIndex(of: 0x0A) else {
            throw RemoteError.failed("")
        }
        let path = String(decoding: output[..<end], as: UTF8.self)
        guard Self.isCanonical(path) else { throw RemoteError.failed("") }
        return (address.with(path: path), Data(output[(end + 1)...]))
    }

    func checksum(
        _ address: RemoteAddress, interactive: Bool
    ) async throws -> String {
        if let machine = address.relayMachine {
            return try await relay.checksum(address.path, on: machine)
        }
        let output = try await run("""
            [ -e "$p" ] || exit 72
            [ -r "$p" ] || exit 73
            echo '--mudedit--'
            cksum < "$p" || exit 73
            """, [address.path], on: address, interactive: interactive)
        return String(decoding: output, as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).prefix(2)
            .joined(separator: " ")
    }

    /// Returns when it is time to look at a file again: as soon as it changes
    /// where the other machine can tell, otherwise after `interval`.
    func waitForChange(
        of address: RemoteAddress, from known: String?, atMost interval: TimeInterval
    ) async {
        if let machine = address.relayMachine, let known,
           (try? await relay.waitForChange(
            of: address.path, on: machine, from: known)) != nil { return }
        try? await Task.sleep(nanoseconds: UInt64(interval * 1e9))
    }

    /// Replaces a file, provided it still has the checksum `expected`; nil
    /// writes whatever is there, or creates it.
    ///
    /// The text goes to a temporary file beside it first and only takes its
    /// place once complete, so a connection lost halfway leaves the original.
    func write(
        _ data: Data, to address: RemoteAddress, expecting expected: String?,
        interactive: Bool
    ) async throws {
        if let machine = address.relayMachine {
            return try await relay.write(
                data, to: address.path, on: machine, expecting: expected)
        }
        _ = try await run("""
            want=$2 size=$3 n=0
            while [ -L "$p" ]; do
                n=$((n + 1)); [ $n -gt 20 ] && exit 72
                l=$(readlink "$p")
                case $l in /*) p=$l;; *) p=${p%/*}/$l;; esac
            done
            [ -d "$p" ] && exit 71
            check() {
                [ "$want" = any ] && return
                [ -e "$p" ] || exit 72
                [ "$(cksum < "$p" | awk '{print $1, $2}')" = "$want" ] || exit 75
            }
            check
            [ -e "$p" ] && [ ! -w "$p" ] && exit 73
            d=${p%/*}
            t=$(mktemp "${d:-/}/.mudedit.XXXXXX" 2>/dev/null) && beside=1 ||
                { t=$(mktemp "${TMPDIR:-/tmp}/mudedit.XXXXXX") || exit 73; beside=; }
            trap 'rm -f "$t"' EXIT
            trap 'exit 1' HUP INT TERM
            # Someone else's file is written in place, which keeps its owner.
            [ -e "$p" ] && [ ! -O "$p" ] && beside=
            if [ -n "$beside" ]; then
                if [ -e "$p" ]; then cp -p "$p" "$t" || exit 73
                else chmod 644 "$t"; fi
            fi
            cat > "$t" || exit 76
            [ "$(wc -c < "$t" | tr -d ' ')" = "$size" ] || exit 76
            check
            if [ -n "$beside" ]; then mv -f "$t" "$p" || exit 73
            else cat "$t" > "$p" || exit 73; fi
            echo '--mudedit--'
            """, [address.path, expected ?? "any", String(data.count)],
            input: data, on: address, interactive: interactive)
    }

    /// A folder's contents, folders first.
    func list(
        _ address: RemoteAddress, interactive: Bool
    ) async throws -> (address: RemoteAddress, entries: [Entry]) {
        if let machine = address.relayMachine {
            throw RemoteError.failed(
                "“\(machine)” only shares the files it has made a link for.")
        }
        let output = try await run("""
            [ -e "$p" ] || exit 72
            cd "$p" || exit 73
            ls . > /dev/null || exit 73
            printf -- '--mudedit--\\n%s\\n' "$(pwd -P)"
            ls -1ApL 2>/dev/null
            exit 0
            """, [address.path], on: address, interactive: interactive)
        var lines = String(decoding: output, as: UTF8.self)
            .split(separator: "\n").map(String.init)
        guard let path = lines.first, Self.isCanonical(path) else {
            throw RemoteError.failed("")
        }
        lines.removeFirst()
        let entries = lines.map { line in
            line.hasSuffix("/")
                ? Entry(name: String(line.dropLast()), isFolder: true)
                : Entry(name: line, isFolder: false)
        }.sorted {
            $0.isFolder != $1.isFolder
                ? $0.isFolder
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return (address.with(path: path), entries)
    }

    private func run(
        _ script: String, _ arguments: [String], input: Data? = nil,
        on address: RemoteAddress, interactive: Bool
    ) async throws -> Data {
        let result = try await shell.run(
            Self.prelude + script, arguments: arguments, input: input,
            on: address, interactive: interactive)
        switch result.status {
        case 0:
            guard let start = result.output.range(of: Data(Self.marker.utf8)) else {
                throw RemoteError.failed(result.errors)
            }
            return Data(result.output[start.upperBound...])
        case 71: throw RemoteError.isFolder
        case 72: throw RemoteError.notFound
        case 73: throw RemoteError.noPermission
        case 74: throw RemoteError.tooLarge
        case 75: throw RemoteError.changed
        case 76: throw RemoteError.connection("The file wasn’t sent completely.")
        case 255: throw RemoteError.connection(result.errors)
        default: throw RemoteError.failed(result.errors)
        }
    }
}
