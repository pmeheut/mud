import CryptoKit
import Foundation

// MARK: - Link

/// A link printed by `mudedit-relay share`: a machine, and one file it shares.
nonisolated struct RelayLink: Equatable, Sendable {
    let machine: String
    let share: String

    /// Reads the web address, or the `mudedit:` one its page hands over. The
    /// server in it is not used: this Mac only talks to the one it was set up
    /// with, whoever wrote the link.
    init?(_ string: String) {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let rest: Substring
        if text.hasPrefix("mudedit://open/") {
            rest = text.dropFirst("mudedit://open/".count)
        } else if text.hasPrefix("https://") || text.hasPrefix("http://"),
                  let mark = text.range(of: "/o#") {
            rest = text[mark.upperBound...]
        } else {
            return nil
        }
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, RelayAddress.isMachine(String(parts[0])),
              parts[1].utf8.count == 22,
              parts[1].utf8.allSatisfy({
                  UInt8(ascii: "a")...UInt8(ascii: "z") ~= $0
                      || UInt8(ascii: "A")...UInt8(ascii: "Z") ~= $0
                      || UInt8(ascii: "0")...UInt8(ascii: "9") ~= $0
                      || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
              }) else { return nil }
        machine = String(parts[0])
        share = String(parts[1])
    }
}

/// A machine reached through the relay is written `+name` where an SSH one has
/// its host, so everything keyed by host tells the two apart.
nonisolated enum RelayAddress {
    static func isMachine(_ name: String) -> Bool {
        name.range(
            of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$", options: .regularExpression)
            != nil
    }
}

nonisolated extension RemoteAddress {
    var relayMachine: String? {
        target.hasPrefix("+") ? String(target.dropFirst()) : nil
    }
    /// The host as a reader knows it.
    var hostName: String { relayMachine ?? host }
}

// MARK: - Client

/// Talks to another machine's `mudedit-relay agent` through the server, which
/// can't read what passes: see `Relay/wire.go`, the other half of this.
nonisolated struct RelayClient: Sendable {
    struct Config: Codable, Sendable {
        let server: String
        let secret: String
        let machine: String
    }

    struct Header: Codable, Equatable, Sendable {
        var id: String?
        var time: Int?
        var op: String?
        var share: String?
        var expected: String?
        var error: String?
        var detail: String?
        var sum: String?
        var path: String?
    }

    struct Keys: Sendable {
        let token: String
        let request, reply: SymmetricKey
        private let route: Data

        init?(secret: String) {
            guard let secret = Data(base64URL: secret), secret.count == 32 else {
                return nil
            }
            func key(_ label: String) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: SymmetricKey(data: secret),
                    info: Data("mudedit-relay v1 \(label)".utf8),
                    outputByteCount: 32)
            }
            token = key("token").withUnsafeBytes { Data($0) }.base64URL
            request = key("request")
            reply = key("reply")
            route = key("route").withUnsafeBytes { Data($0) }
        }

        func route(for machine: String) -> String {
            SHA256.hash(data: route + Data(machine.utf8)).prefix(16)
                .map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Shared with the command-line program, which writes it.
    var folder = ProcessInfo.processInfo.environment["MUDEDIT_RELAY_HOME"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/mudedit", isDirectory: true)
    /// Replaced by tests.
    var send: @Sendable (URLRequest) async throws -> (Data, Int) = { request in
        let (data, response) = try await RelayClient.session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 75
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private func config() throws -> (Config, Keys) {
        guard let data = try? Data(
            contentsOf: folder.appendingPathComponent("relay.json")) else {
            throw RemoteError.failed(
                "This Mac isn’t set up for links yet. Run “mudedit-relay join” in Terminal.")
        }
        guard let config = try? JSONDecoder().decode(Config.self, from: data),
              let keys = Keys(secret: config.secret) else {
            throw RemoteError.failed("The link settings of this Mac are damaged.")
        }
        return (config, keys)
    }

    // MARK: Operations

    /// The file here that a link names, when it was made on this very Mac.
    func localFile(for link: RelayLink) -> URL? {
        guard let config = try? config().0, config.machine == link.machine,
              let data = try? Data(
                contentsOf: folder.appendingPathComponent("shares.json")),
              let path = try? JSONDecoder()
                .decode([String: String].self, from: data)[link.share]
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    func open(_ link: RelayLink) async throws -> (address: RemoteAddress, data: Data) {
        let (header, data) = try await ask(
            Header(op: "open", share: link.share), of: link.machine)
        // As over SSH, it decides where the copy is written here.
        guard let path = header.path, RemoteFiles.isCanonical(path),
              let address = RemoteAddress(host: "+" + link.machine, path: path) else {
            throw RemoteError.failed("")
        }
        return (address, data)
    }

    func read(_ path: String, on machine: String) async throws -> Data {
        try await ask(Header(op: "read", path: path), of: machine).1
    }

    func checksum(_ path: String, on machine: String) async throws -> String {
        guard let sum = try await ask(
            Header(op: "sum", path: path), of: machine).0.sum else {
            throw RemoteError.failed("")
        }
        return sum
    }

    /// Returns once the file is no longer the version known, or after a while.
    func waitForChange(
        of path: String, on machine: String, from known: String
    ) async throws {
        _ = try await ask(
            Header(op: "watch", expected: known, path: path), of: machine)
    }

    func write(
        _ data: Data, to path: String, on machine: String, expecting expected: String?
    ) async throws {
        _ = try await ask(
            Header(op: "write", expected: expected, path: path), data, of: machine)
    }

    // MARK: Messages

    private func ask(
        _ header: Header, _ data: Data = Data(), of machine: String
    ) async throws -> (Header, Data) {
        let (config, keys) = try config()
        guard let url = URL(
            string: config.server + "/v1/call/" + keys.route(for: machine)) else {
            throw RemoteError.failed("The link settings of this Mac are damaged.")
        }
        var header = header
        let id = UUID().uuidString
        header.id = id
        header.time = Int(Date().timeIntervalSince1970)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer " + keys.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.seal(header, data, with: keys.request, for: machine)

        let answer: Data, status: Int
        do {
            (answer, status) = try await send(request)
        } catch {
            throw RemoteError.connection(error.localizedDescription)
        }
        switch status {
        case 200: break
        case 401: throw RemoteError.connection("The server doesn’t accept this Mac.")
        case 413: throw RemoteError.tooLarge
        case 503: throw RemoteError.connection("“\(machine)” isn’t connected.")
        case 504: throw RemoteError.connection("“\(machine)” doesn’t answer.")
        default: throw RemoteError.connection("The server answered with error \(status).")
        }
        guard let (reply, content) = try? Self.open(
            answer, with: keys.reply, for: id) else {
            throw RemoteError.connection("The answer can’t be read.")
        }
        switch reply.error {
        case nil: return (reply, content)
        case "notShared":
            throw RemoteError.failed("This file isn’t shared by “\(machine)”.")
        case "notFound": throw RemoteError.notFound
        case "noPermission": throw RemoteError.noPermission
        case "tooLarge": throw RemoteError.tooLarge
        case "changed": throw RemoteError.changed
        default: throw RemoteError.failed(reply.detail ?? "")
        }
    }

    /// The length of the header, the header, then the file. `context` is what
    /// a message can't be moved away from: its machine, or the request it answers.
    static func seal(
        _ header: Header, _ data: Data, with key: SymmetricKey, for context: String
    ) throws -> Data {
        let text = try JSONEncoder().encode(header)
        var plain = withUnsafeBytes(of: UInt32(text.count).bigEndian) { Data($0) }
        plain += text
        plain += data
        // Never nil with the standard nonce size.
        return try AES.GCM.seal(
            plain, using: key, authenticating: Data(context.utf8)).combined!
    }

    static func open(
        _ message: Data, with key: SymmetricKey, for context: String
    ) throws -> (Header, Data) {
        let plain = try AES.GCM.open(
            .init(combined: message), using: key, authenticating: Data(context.utf8))
        let size = plain.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard plain.count >= 4, size <= plain.count - 4 else {
            throw CocoaError(.coderInvalidValue)
        }
        let body = plain.dropFirst(4)
        return (try JSONDecoder().decode(Header.self, from: Data(body.prefix(size))),
                Data(body.dropFirst(size)))
    }
}

nonisolated extension Data {
    init?(base64URL text: String) {
        let plain = text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: plain.padding(
            toLength: (plain.count + 3) / 4 * 4, withPad: "=", startingAt: 0))
    }

    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
