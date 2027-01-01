import CryptoKit
import Foundation
import Testing
@testable import Mud

/// Stands in for the server and the agent behind it. The real ones are tested
/// in `Relay/`; the fixed values below come from them.
private nonisolated final class FakeAgent: @unchecked Sendable {
    let keys = RelayClient.Keys(secret: Data(repeating: 7, count: 32).base64URL)!
    var files: [String: Data] = [:]
    var status = 200
    /// Answers with this path, as a hostile machine could.
    var forgedPath: String?
    var garbled = false

    func answer(_ request: URLRequest) async throws -> (Data, Int) {
        guard status == 200 else { return (Data(), status) }
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + keys.token)
        #expect(request.url?.absoluteString
            == "https://relay.test/v1/call/" + keys.route(for: "studio"))
        let (header, data) = try RelayClient.open(
            try #require(request.httpBody), with: keys.request, for: "studio")
        var reply = RelayClient.Header()
        var content = Data()
        let path = header.op == "open" ? "/docs/a.md" : header.path ?? ""
        while header.op == "watch", let now = files[path],
              Checksum.of(now) == header.expected {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        if let now = files[path] {
            switch header.op {
            case "open", "read":
                content = now
                reply.path = forgedPath ?? path
            case "sum", "watch": reply.sum = Checksum.of(now)
            case "write" where header.expected == nil || header.expected == Checksum.of(now):
                files[path] = data
            default: reply.error = "changed"
            }
        } else {
            reply.error = "notShared"
        }
        return (try RelayClient.seal(
            reply, content, with: keys.reply,
            for: garbled ? "another request" : try #require(header.id)), 200)
    }
}

/// Inside `RemoteTests` so the two take turns: both move `RemoteMirror.root`.
extension RemoteTests {
    @MainActor @Suite struct RelayTests {
        private static let id = "abcdefghijklmnopqrstu_"
        private let agent = FakeAgent()
        private let documents = RemoteDocuments()
        private let folder: URL
        private let link = RelayLink("https://relay.test/o#studio/\(id)/a.md")!

        init() throws {
            folder = try makeTempDirectory()
            RemoteMirror.root = try makeTempDirectory()
            try configure(machine: "laptop")
            documents.files.relay.folder = folder
            documents.files.relay.send = { [agent] in try await agent.answer($0) }
            agent.files["/docs/a.md"] = Data("one".utf8)
        }

        private func configure(machine: String) throws {
            try JSONEncoder().encode(RelayClient.Config(
                server: "https://relay.test",
                secret: Data(repeating: 7, count: 32).base64URL, machine: machine))
                .write(to: folder.appendingPathComponent("relay.json"))
        }

        @Test func readsLinks() {
            #expect(link.machine == "studio" && link.share == Self.id)
            #expect(RelayLink("mudedit://open/studio/\(Self.id)/a%20b.md") == link)
            #expect(RelayLink(" http://127.0.0.1:1/o#studio/\(Self.id)\n") == link)
            for bad in ["https://relay.test/o", "https://relay.test/o#studio/short/a.md",
                        "https://relay.test/o#../\(Self.id)/a.md", "mac:/o#studio/\(Self.id)",
                        "mudedit://open/a b/\(Self.id)", "mudedit://other/studio/\(Self.id)"] {
                #expect(RelayLink(bad) == nil, "\(bad)")
            }
        }

        @Test func speaksTheSameLanguageAsTheAgent() throws {
            #expect(agent.keys.token == "rin4kSh57RAJAZqXTafU-9X0_8F5i-uCU4cE3jj39gY")
            #expect(agent.keys.route(for: "studio") == "7018663f51b0d63aeea339b3c4197e08")
            let (header, data) = try RelayClient.open(
                try #require(Data(base64Encoded:
                    "yvec3UmVXlOu7ZOqp4EFyJbDIhQY1Z4EIstLgyxyQs7ps1h173Mk/mWW5UBwlx3KqT6Pnd7Bi4I=")),
                with: agent.keys.reply, for: "q1")
            #expect(header == RelayClient.Header(path: "/a é.md"))
            #expect(String(decoding: data, as: UTF8.self) == "été")
        }

        @Test func opensSendsAndFollows() async throws {
            let url = try await documents.fetch(link)
            #expect(try String(contentsOf: url, encoding: .utf8) == "one")
            let record = try #require(RemoteMirror.record(for: url))
            #expect(record.address.hostName == "studio")
            #expect(record.address.path == "/docs/a.md")
            #expect(RemoteAddress(record.address.display) == record.address)

            let document = RemoteDocument(record: record, localURL: url, files: documents.files)
            try Data("two".utf8).write(to: url)
            await document.sync()
            #expect(document.status == .synced)
            #expect(agent.files["/docs/a.md"] == Data("two".utf8))

            agent.files["/docs/a.md"] = Data("three".utf8)
            await document.sync()
            #expect(try String(contentsOf: url, encoding: .utf8) == "three")

            agent.files["/docs/a.md"] = Data("theirs".utf8)
            try Data("mine".utf8).write(to: url)
            await document.sync()
            #expect(document.status == .conflict)
            #expect(agent.files["/docs/a.md"] == Data("theirs".utf8))
        }

        @Test func aChangeThereShowsAtOnce() async throws {
            let url = try await documents.fetch(link)
            let document = RemoteDocument(
                record: try #require(RemoteMirror.record(for: url)),
                localURL: url, files: documents.files)
            document.start(every: 60)
            defer { document.stop() }
            try await Task.sleep(nanoseconds: 200_000_000)
            agent.files["/docs/a.md"] = Data("two".utf8)
            await pumpUntil {
                (try? String(contentsOf: url, encoding: .utf8)) == "two" }
            #expect(try String(contentsOf: url, encoding: .utf8) == "two")
        }

        @Test func aLinkToThisMacOpensTheOriginal() async throws {
            try configure(machine: "studio")
            try JSONEncoder().encode([Self.id: "/here/a.md"])
                .write(to: folder.appendingPathComponent("shares.json"))
            #expect(try await documents.fetch(link).path == "/here/a.md")
        }

        @Test func aMachineCantWriteOutsideTheCopies() async {
            for path in ["/../../../evil.md", "/a/../../evil.md", "evil.md"] {
                agent.forgedPath = path
                await #expect(throws: RemoteError.self) { try await documents.fetch(link) }
            }
        }

        @Test func namesWhatWentWrong() async throws {
            agent.status = 503
            await #expect(throws: RemoteError.connection("“studio” isn’t connected.")) {
                try await documents.fetch(link) }
            agent.status = 401
            await #expect(throws: RemoteError.connection("The server doesn’t accept this Mac.")) {
                try await documents.fetch(link) }
            agent.status = 200
            agent.garbled = true
            await #expect(throws: RemoteError.connection("The answer can’t be read.")) {
                try await documents.fetch(link) }
            agent.garbled = false
            agent.files = [:]
            await #expect(throws: RemoteError.failed("This file isn’t shared by “studio”.")) {
                try await documents.fetch(link) }
            try FileManager.default.removeItem(at: folder.appendingPathComponent("relay.json"))
            await #expect(throws: RemoteError.self) { try await documents.fetch(link) }
        }
    }
}
