import AppKit
import Testing
import WebKit
@testable import Mud

/// Runs the scripts on this machine, standing in for the other one.
private final class LocalShell: RemoteShell, @unchecked Sendable {
    var isDown = false
    /// Runs before a script, to change files at an awkward moment.
    var before: ((String) -> Void)?
    /// Cuts what is sent, as a lost connection would.
    var truncate = false
    /// Answers every script with this, as a hostile server could.
    var forged: String?

    func run(
        _ script: String, arguments: [String], input: Data?,
        on address: RemoteAddress, interactive: Bool
    ) async throws -> (status: Int32, output: Data, errors: String) {
        if isDown { return (255, Data(), "Connection refused") }
        if let forged { return (0, Data(forged.utf8), "") }
        before?(script)
        return try await SSHShell.launch(
            "/bin/sh", ["-c", "echo Welcome; " + script, "mudedit"] + arguments,
            input: truncate ? input?.dropLast() : input)
    }
}

@MainActor @Suite(.serialized) struct RemoteTests {
    private let shell = LocalShell()
    private let folder: URL
    private let documents = RemoteDocuments()

    init() throws {
        folder = URL(fileURLWithPath: try #require(
            realpath(makeTempDirectory().path, nil).map { String(cString: $0) }))
        RemoteMirror.root = try makeTempDirectory()
        documents.files = RemoteFiles(shell: shell)
    }

    private func address(_ name: String) -> RemoteAddress {
        RemoteAddress(host: "mac", path: folder.path + "/" + name)!
    }
    private func put(_ text: String, _ name: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }
    private func there(_ name: String) throws -> String {
        try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }
    /// Opens without the timers, so a test decides when things happen.
    private func link(_ name: String) async throws -> RemoteDocument {
        let url = try await documents.fetch(address(name))
        return RemoteDocument(
            record: try #require(RemoteMirror.record(for: url)),
            localURL: url, files: documents.files)
    }
    private func here(_ document: RemoteDocument) throws -> String {
        try String(contentsOf: document.localURL, encoding: .utf8)
    }
    private func edit(_ document: RemoteDocument, _ text: String) throws {
        try Data(text.utf8).write(to: document.localURL)
    }

    // MARK: Addresses

    @Test(arguments: [
        ("mac:/a/b.md", "mac", nil, "/a/b.md"),
        ("me@mac.local:notes/b.md", "me@mac.local", nil, "~/notes/b.md"),
        ("/ssh:me@mac:/a b.md", "me@mac", nil, "/a b.md"),
        ("ssh://me@mac:2222/a%20b.md", "me@mac", 2222, "/a b.md"),
        ("sftp://mac/~/b.md", "mac", nil, "~/b.md"),
        ("`/Users/me/b.md`\n", "last", nil, "/Users/me/b.md"),
        ("mac:", "mac", nil, "~/"),
    ] as [(String, String, Int?, String)])
    func readsAddresses(_ text: String, _ target: String, _ port: Int?, _ path: String) throws {
        let address = try #require(RemoteAddress(text, defaultHost: "last"))
        #expect(address.target == target)
        #expect(address.port == port)
        #expect(address.path == path)
        #expect(RemoteAddress(address.display) == address)
    }

    @Test(arguments: ["-oProxyCommand=x:/a", "a b:/a", "../x:/a", "$(x):/a", ":/a", "word"])
    func refusesUnsafeHosts(_ text: String) {
        #expect(RemoteAddress(text) == nil)
    }

    @Test func checksumIsTheOneOfCksum() async throws {
        for data in [Data(), Data("été\n".utf8), Data(repeating: 7, count: 70_000)] {
            let result = try await SSHShell.launch("/usr/bin/cksum", [], input: data)
            #expect(String(decoding: result.output, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines) == Checksum.of(data))
        }
    }

    @Test func quotesForTheShell() async throws {
        let odd = "it's $HOME \"`x`\" \\ é"
        let result = try await SSHShell.launch(
            "/bin/sh", ["-c", "printf %s " + SSHShell.quoted(odd)], input: nil)
        #expect(String(decoding: result.output, as: UTF8.self) == odd)
    }

    // MARK: Scripts

    @Test func writesKeepWhatBelongsToTheFile() async throws {
        let name = "it's \"été\" $x.md"
        try put("old", name)
        let target = folder.appendingPathComponent(name)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o640], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(
            atPath: folder.path + "/link.md", withDestinationPath: name)
        try await documents.files.write(
            Data("new".utf8), to: address("link.md"),
            expecting: Checksum.of(Data("old".utf8)), interactive: false)
        #expect(try there(name) == "new")
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        #expect(attributes[.posixPermissions] as? Int == 0o640)
        #expect(try FileManager.default.destinationOfSymbolicLink(
            atPath: folder.path + "/link.md") == name)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func aCutTransferLeavesTheOriginal() async throws {
        try put("original", "a.md")
        shell.truncate = true
        await #expect(throws: RemoteError.self) {
            try await documents.files.write(
                Data("something else".utf8), to: address("a.md"),
                expecting: nil, interactive: false)
        }
        #expect(try there("a.md") == "original")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["a.md"])
    }

    @Test func aFolderThatCantBeWrittenStillTakesAWrite() async throws {
        try put("old", "a.md")
        let set = { try FileManager.default.setAttributes(
            [.posixPermissions: $0], ofItemAtPath: folder.path) }
        try set(0o555)
        defer { try? set(0o755) }
        try await documents.files.write(
            Data("new".utf8), to: address("a.md"), expecting: nil, interactive: false)
        #expect(try there("a.md") == "new")
    }

    @Test func namesWhatWentWrong() async throws {
        try put("x", "locked.md")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0], ofItemAtPath: folder.path + "/locked.md")
        let files = documents.files
        await #expect(throws: RemoteError.notFound) {
            try await files.read(address("no.md"), interactive: false) }
        await #expect(throws: RemoteError.noPermission) {
            try await files.read(address("locked.md"), interactive: false) }
        await #expect(throws: RemoteError.isFolder) {
            try await files.read(address(""), interactive: false) }
        shell.isDown = true
        await #expect(throws: RemoteError.connection("Connection refused")) {
            try await files.read(address("no.md"), interactive: false) }
    }

    @Test(arguments: ["/../../../evil.md", "/a/../../evil.md", "/a/./b.md", "evil.md"])
    func aServerCantWriteOutsideTheCopies(_ path: String) async throws {
        shell.forged = "--mudedit--\n\(path)\nevil"
        await #expect(throws: RemoteError.self) {
            try await documents.fetch(address("a.md")) }
        await #expect(throws: RemoteError.self) {
            try await documents.files.list(address(""), interactive: false) }
        let outside = RemoteMirror.url(
            for: RemoteAddress(host: "mac", path: "/../../evil.md")!)
        #expect(throws: (any Error).self) {
            try RemoteMirror.write(Data(), to: outside) }
        #expect(!FileManager.default.fileExists(atPath: outside.path))
    }

    // MARK: Staying in step

    @Test func changesTravelBothWays() async throws {
        try put("one", "a.md")
        let document = try await link("a.md")
        #expect(try here(document) == "one")
        try edit(document, "two")
        await document.sync()
        #expect(try there("a.md") == "two")
        try put("three", "a.md")
        await document.sync()
        #expect(try here(document) == "three")
        #expect(document.status == .synced)
        #expect(!document.hasUnsentChanges)
    }

    @Test func aConflictLosesNothingUntilChosen() async throws {
        try put("one", "a.md")
        let document = try await link("a.md")
        try edit(document, "mine")
        try put("theirs", "a.md")
        await document.sync()
        await document.sync()
        #expect(document.status == .conflict)
        #expect(try here(document) == "mine")
        #expect(try there("a.md") == "theirs")
        try await document.keepMine()
        #expect(try there("a.md") == "mine")
        #expect(document.status == .synced)

        try edit(document, "mine 2")
        try put("theirs 2", "a.md")
        await document.sync()
        try await document.useRemote()
        #expect(try here(document) == "theirs 2")
        #expect(!document.hasUnsentChanges)
    }

    @Test func theSameChangeOnBothSidesIsNoConflict() async throws {
        try put("one", "a.md")
        let document = try await link("a.md")
        try edit(document, "two")
        try put("two", "a.md")
        await document.sync()
        #expect(document.status == .synced)
        #expect(!document.hasUnsentChanges)
    }

    @Test func anEditMadeDuringAFetchIsKept() async throws {
        try put("one", "a.md")
        let document = try await link("a.md")
        try put("theirs", "a.md")
        shell.before = { script in
            if script.contains("cat \"$p\" ||") {
                try? Data("mine".utf8).write(to: document.localURL)
            }
        }
        await document.sync()
        #expect(try here(document) == "mine")
        #expect(document.status == .conflict)
    }

    @Test func unsentChangesSurviveReopening() async throws {
        try put("one", "a.md")
        let first = try await link("a.md")
        shell.isDown = true
        try edit(first, "offline")
        await first.sync()
        #expect(first.status == .failed("Connection refused", unsent: true))
        shell.isDown = false
        let second = try await link("a.md")
        #expect(try here(second) == "offline")
        await second.sync()
        #expect(try there("a.md") == "offline")
    }

    @Test func aDeletedFileIsNotSilentlyBroughtBack() async throws {
        try put("one", "a.md")
        let document = try await link("a.md")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("a.md"))
        try edit(document, "two")
        await document.sync()
        #expect(document.status == .conflict)
        try await document.keepMine()
        #expect(try there("a.md") == "two")
    }

    @Test func aLinkBesideACopyNamesTheSameMachine() async throws {
        try put("one", "a.md")
        let url = try await documents.fetch(address("a.md"))
        let sibling = url.deletingLastPathComponent().appendingPathComponent("b.md")
        #expect(RemoteMirror.address(for: sibling) == address("b.md"))
        #expect(RemoteMirror.address(for: folder.appendingPathComponent("a.md")) == nil)
    }

    @Test func aPageLeadsToNoOtherMachine() async throws {
        try put("one", "a.md")
        let page = try await documents.fetch(address("a.md"))
        let beside = page.deletingLastPathComponent().appendingPathComponent("i.png")
        let other = RemoteMirror.url(
            for: try #require(RemoteAddress(host: "other", path: "/i.png")))
        let here = folder.appendingPathComponent("a.md")
        #expect(RemoteMirror.allows(beside, from: page))
        #expect(!RemoteMirror.allows(other, from: page))
        #expect(!RemoteMirror.allows(other, from: here))
        #expect(!RemoteMirror.allows(other, from: nil))
        #expect(RemoteMirror.allows(here, from: page))
        let up = String(repeating: "../", count: 30) + other.path.dropFirst()
        #expect(DocumentModel.resolve(
            source: up, baseURL: page, onDenied: nil) == nil)
    }

    /// In a real page, since it is WebKit that says which page asks.
    @Test func anImageIsFetchedOnlyFromThePagesMachine() async throws {
        try put("one", "a.md")
        try put("image", "i.png")
        let page = try await documents.fetch(address("a.md"))
        let beside = page.deletingLastPathComponent().appendingPathComponent("i.png")
        let other = RemoteMirror.url(
            for: try #require(RemoteAddress(host: "other", path: beside.path)))
        try RemoteMirror.write(Data("old".utf8), to: beside)
        try RemoteMirror.write(Data("old".utf8), to: other)
        let shared = RemoteDocuments.shared.files
        RemoteDocuments.shared.files = documents.files
        defer { RemoteDocuments.shared.files = shared }
        let webView = WKWebView(
            frame: .zero, configuration: MudJSBridge.makeConfiguration(scripts: []))
        for (image, status) in [(beside, 200), (other, 403)] {
            let handler = LocalFileSchemeHandler()
            let asset = try #require(URL(string: "mud-asset://"
                + (image.path.addingPercentEncoding(
                    withAllowedCharacters: .urlPathAllowed) ?? "")))
            webView.loadHTMLString("<p>page</p>", baseURL: page)
            #expect(await pumpUntil(timeout: 5) { !webView.isLoading })
            let task = SchemeTask(asset)
            handler.webView(webView, start: task)
            #expect(await pumpUntil(timeout: 5) { task.isFinished })
            #expect(task.status == status)
            if status == 200 { #expect(task.body == Data("image".utf8)) }
        }
    }

    // MARK: Browser

    @Test func completesLikeEmacs() async throws {
        try put("", "notes-a.md")
        try put("", "notes-b.md")
        try put("", "photo.png")
        try FileManager.default.createDirectory(
            atPath: folder.path + "/plans", withIntermediateDirectories: false)
        let browser = RemoteBrowser(
            documents: documents, hosts: ["mac"], lastFolder: address("").display)
        #expect(await pumpUntil(timeout: 5) { browser.rows.count == 3 })
        #expect(browser.rows.map(\.title) == ["plans", "notes-a.md", "notes-b.md"])
        browser.text = address("NO").display
        browser.complete()
        #expect(browser.text == address("notes-").display)
        browser.text = address("pl").display
        browser.complete()
        #expect(browser.text == address("plans/").display)
        var opened: URL?
        browser.onOpen = { opened = $0 }
        // A path as Claude gives it, without its host.
        browser.text = folder.path + "/notes-a.md"
        browser.accept()
        #expect(await pumpUntil(timeout: 5) { opened != nil })
        #expect(opened == RemoteMirror.url(for: address("notes-a.md")))
    }

    @Test func readsHostsFromTheConfig() {
        #expect(RemoteBrowser.hosts(inConfig: "Host a b*\n HostName x\nhost=c\n")
            == ["a", "c"])
    }

    // MARK: In a window

    @Test func aWindowEditsTheRemoteFile() async throws {
        let shared = RemoteDocuments.shared
        let (files, interval) = (shared.files, shared.checkInterval)
        shared.files = documents.files
        shared.checkInterval = 0.2
        defer { (shared.files, shared.checkInterval) = (files, interval) }
        try put("# Hello\n", "w.md")
        let url = try await shared.fetch(address("w.md"))
        NSDocumentController.shared.openDocument(
            withContentsOf: url, display: true) { _, _, _ in }
        let controller = try #require(NSApp.windows.lazy
            .compactMap { $0.windowController as? DocumentWindowController }
            .first { $0.fileURL == url })
        #expect(controller.window?.subtitle == "mac:\(folder.path)")
        controller.editWhenLoaded()
        #expect(await pumpUntil(timeout: 5) { controller.state.isEditing })
        controller.editor.textView.insertText(
            "X", replacementRange: NSRange(location: 0, length: 0))
        #expect(controller.editor.save(reason: .save))
        #expect(await pumpUntil(timeout: 5) { (try? there("w.md")) == "X# Hello\n" })

        try put("# From Claude\n", "w.md")
        #expect(await pumpUntil(timeout: 5) {
            controller.editor.text == "# From Claude\n" })

        shell.isDown = true
        #expect(await pumpUntil(timeout: 5) { controller.state.notice?.kind == .remote })
        shell.isDown = false
        #expect(await pumpUntil(timeout: 5) { controller.state.notice == nil })

        // Closing sends what it saves.
        controller.editor.textView.insertText(
            "Y", replacementRange: NSRange(location: 0, length: 0))
        controller.window?.performClose(nil)
        #expect(await pumpUntil(timeout: 5) {
            (try? there("w.md")) == "Y# From Claude\n" })
        // Asked too early this would quit the test host once sent.
        #expect(await pumpUntil {
            RemoteMirror.record(for: url)?.base
                == Checksum.of(Data("Y# From Claude\n".utf8))
        })
        #expect(shared.readyToQuit())
    }
}

private final class SchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var status = 0
    var body = Data()
    var isFinished = false

    init(_ url: URL) { request = URLRequest(url: url) }

    func didReceive(_ response: URLResponse) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
    }
    func didReceive(_ data: Data) { body += data }
    func didFinish() { isFinished = true }
    func didFailWithError(_ error: any Error) { isFinished = true }
}
