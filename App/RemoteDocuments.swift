import AppKit
import Combine

// MARK: - Mirror

/// Where the working copies of remote files are kept: `<root>/<host>/<path>`.
/// Keeping the remote folder structure is what makes a document's relative
/// links and images resolve to other addresses on the same machine.
///
/// Everything else in Mud works on the copy as on any local file.
enum RemoteMirror {
    /// Changed only by tests.
    nonisolated(unsafe) static var root: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "MudEdit")
        .appendingPathComponent("Remote", isDirectory: true)

    /// What is known about a copy, stored apart from it.
    nonisolated struct Record: Codable, Equatable {
        let address: RemoteAddress
        /// The checksum of the remote version the copy started from. A copy
        /// that no longer matches holds text the other machine doesn't have.
        var base: String
    }

    nonisolated static func contains(_ url: URL) -> Bool {
        url.isFileURL && url.standardized.path.hasPrefix(root.standardized.path + "/")
    }

    nonisolated static func url(for address: RemoteAddress) -> URL {
        // ":" is what Finder shows as "/"; "#" can't be in a host.
        let host = address.host.replacingOccurrences(of: ":", with: "#")
        return URL(fileURLWithPath: root.path + "/" + host + address.path)
    }

    /// The address a copy stands for. Also answers for a file never fetched,
    /// which is what a link from one remote document to another names.
    nonisolated static func address(for url: URL) -> RemoteAddress? {
        guard contains(url) else { return nil }
        if let record = record(for: url) { return record.address }
        let relative = url.standardized.path
            .dropFirst(root.standardized.path.count + 1)
        guard let slash = relative.firstIndex(of: "/") else { return nil }
        return RemoteAddress(
            host: relative[..<slash].replacingOccurrences(of: "#", with: ":"),
            path: String(relative[slash...]))
    }

    /// Whether a page may lead to a file: to a copy, only from a document on the
    /// same machine. What a document says must not make Mud call another one.
    nonisolated static func allows(_ url: URL, from page: URL?) -> Bool {
        guard let machine = folder(of: url) else { return true }
        return machine == page.flatMap(folder(of:))
    }

    private nonisolated static func folder(of url: URL) -> Substring? {
        guard contains(url) else { return nil }
        return url.standardized.path
            .dropFirst(root.standardized.path.count + 1)
            .prefix { $0 != "/" }
    }

    private nonisolated static func recordURL(for url: URL) -> URL {
        let relative = url.standardized.path
            .dropFirst(root.standardized.path.count + 1)
        return URL(fileURLWithPath: root.path + "/.records/" + relative + ".json")
    }

    nonisolated static func record(for url: URL) -> Record? {
        guard contains(url),
              let data = try? Data(contentsOf: recordURL(for: url)) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    nonisolated static func save(_ record: Record, for url: URL) throws {
        try write(JSONEncoder().encode(record), to: recordURL(for: url))
    }

    /// Refuses anything outside the mirror, whatever address it came from.
    nonisolated static func write(_ data: Data, to url: URL) throws {
        guard contains(url) else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Remote document

/// Keeps one working copy and its remote file in step: sends the copy when
/// anything here changes it, fetches the file when anything there does.
@MainActor final class RemoteDocument: ObservableObject {
    enum Status: Equatable {
        case synced
        /// `unsent`: the copy holds text the other machine doesn't have.
        case failed(String, unsent: Bool)
        /// Both sides changed. Nothing moves until the reader chooses.
        case conflict
    }

    let address: RemoteAddress
    let localURL: URL
    @Published private(set) var status: Status = .synced

    private let files: RemoteFiles
    private var base: String
    private var watcher: FileWatcher?
    private var polling: Task<Void, Never>?
    private var running: Task<Void, Never>?
    private var runAgain = false

    init(record: RemoteMirror.Record, localURL: URL, files: RemoteFiles) {
        address = record.address
        base = record.base
        self.localURL = localURL
        self.files = files
    }

    func start(every interval: TimeInterval) {
        watcher = FileWatcher(url: localURL) { [weak self] in
            Task { await self?.sync() }
        }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                guard let (files, address, known) = self?.watched else { return }
                await files.waitForChange(of: address, from: known, atMost: interval)
            }
        }
    }

    /// The version to wait for a change from; none while the two sides differ,
    /// which would be answered at once, over and over.
    private var watched: (RemoteFiles, RemoteAddress, String?) {
        (files, address, status == .synced ? base : nil)
    }

    func stop() {
        polling?.cancel()
        polling = nil
        watcher = nil
    }

    var hasUnsentChanges: Bool {
        guard let data = try? Data(contentsOf: localURL) else { return false }
        return Checksum.of(data) != base
    }

    /// Brings both sides in step, returning once they are or can't be. Calls
    /// that arrive meanwhile are answered by one more pass, never by a second
    /// one alongside.
    func sync(interactive: Bool = false) async {
        if let running {
            runAgain = true
            return await running.value
        }
        let task = Task {
            repeat {
                runAgain = false
                await pass(interactive: interactive)
            } while runAgain
            running = nil
        }
        running = task
        await task.value
    }

    private func pass(interactive: Bool) async {
        if status == .conflict { return set(.conflict) }
        guard let local = try? Data(contentsOf: localURL) else { return }
        let sum = Checksum.of(local)
        do {
            if sum != base {
                try await send(local, sum: sum, interactive: interactive)
            } else if try await files.checksum(
                address, interactive: interactive) != base {
                let remote = try await files.read(
                    address, interactive: interactive).data
                // Something may have been saved here during the fetch.
                guard let now = try? Data(contentsOf: localURL),
                      Checksum.of(now) == base else {
                    runAgain = true
                    return
                }
                try take(remote)
            }
            set(.synced)
        } catch RemoteError.changed {
            set(.conflict)
        } catch {
            if error as? RemoteError == .notFound, sum != base {
                set(.conflict)
            } else {
                set(.failed(error.localizedDescription, unsent: hasUnsentChanges))
            }
        }
    }

    private func send(_ data: Data, sum: String, interactive: Bool) async throws {
        do {
            try await files.write(
                data, to: address, expecting: base, interactive: interactive)
        } catch RemoteError.changed {
            // The same change made on both sides is no conflict. It is also
            // what a send looks like whose answer got lost.
            guard try await files.checksum(address, interactive: interactive) == sum
            else { throw RemoteError.changed }
        }
        try setBase(sum)
    }

    private func take(_ data: Data) throws {
        try RemoteMirror.write(data, to: localURL)
        try setBase(Checksum.of(data))
    }

    private func setBase(_ sum: String) throws {
        base = sum
        try RemoteMirror.save(.init(address: address, base: sum), for: localURL)
    }

    /// Always publishes, even the same status again: the window's one notice
    /// may have been replaced by another since.
    private func set(_ new: Status) { status = new }

    // MARK: Conflicts

    /// Sends the version here over whatever is there.
    func keepMine() async throws {
        let mine = try Data(contentsOf: localURL)
        var theirs: String?
        do {
            theirs = try await files.checksum(address, interactive: true)
        } catch RemoteError.notFound {}
        try await files.write(
            mine, to: address, expecting: theirs, interactive: true)
        try setBase(Checksum.of(mine))
        set(.synced)
        await sync()
    }

    /// Replaces the version here with the one there.
    func useRemote() async throws {
        try take(try await files.read(address, interactive: true).data)
        set(.synced)
    }
}

// MARK: - Remote documents

/// The remote files open in this run of the app.
@MainActor final class RemoteDocuments {
    static let shared = RemoteDocuments()

    var files = RemoteFiles(shell: SSHShell())
    var checkInterval: TimeInterval = 4
    private var open: [URL: RemoteDocument] = [:]

    /// Fetches the file at `address`, unless a copy here has unsent changes,
    /// and returns the copy to open.
    func fetch(_ address: RemoteAddress, interactive: Bool = true) async throws -> URL {
        let (address, data) = try await files.read(address, interactive: interactive)
        return try adopt(data, from: address)
    }

    /// The file a link names: the original when it is on this Mac.
    func fetch(_ link: RelayLink) async throws -> URL {
        if let url = files.relay.localFile(for: link) { return url }
        let (address, data) = try await files.relay.open(link)
        return try adopt(data, from: address)
    }

    private func adopt(_ data: Data, from address: RemoteAddress) throws -> URL {
        let url = RemoteMirror.url(for: address)
        // A Mac usually ignores case in names and the other machine may not:
        // two files there could land on one copy here.
        if let record = RemoteMirror.record(for: url), record.address != address,
           open.values.contains(where: { $0.address == record.address })
            || hasUnsentChanges(url, base: record.base) {
            throw RemoteError.failed(
                "“\(record.address.name)” is too close in name to be open too. "
                    + "Close it first.")
        } else if RemoteMirror.record(for: url)?.address != address {
            try RemoteMirror.write(data, to: url)
            try RemoteMirror.save(
                .init(address: address, base: Checksum.of(data)), for: url)
        }
        // Otherwise the copy opens as it is and is brought up to date by its
        // first sync, which knows what to do with unsent changes.
        return url
    }

    private func hasUnsentChanges(_ url: URL, base: String) -> Bool {
        (try? Data(contentsOf: url)).map { Checksum.of($0) != base } ?? false
    }

    /// The live link for a document window's file; nil for a local file.
    func document(for url: URL) -> RemoteDocument? {
        if let document = open[url] { return document }
        guard let record = RemoteMirror.record(for: url) else { return nil }
        let document = RemoteDocument(record: record, localURL: url, files: files)
        open[url] = document
        document.start(every: checkInterval)
        return document
    }

    /// The document's window has closed: what it saved last may still have to
    /// be sent.
    func close(_ document: RemoteDocument) {
        Task {
            await document.sync()
            // Reopened meanwhile.
            guard !NSApp.windows.contains(where: {
                $0.isVisible && ($0.windowController as? DocumentWindowController)?
                    .fileURL == document.localURL
            }) else { return }
            document.stop()
            open[document.localURL] = nil
            if document.hasUnsentChanges, !isQuitting {
                Self.unsentAlert(for: [document]).runModal()
            }
        }
    }

    // MARK: Quitting

    private var isQuitting = false
    private var mayQuit = false

    /// Whether the app can quit now. When changes are still to be sent it
    /// can't: they are sent, and the quit is asked for again.
    func readyToQuit() -> Bool {
        if mayQuit { return true }
        let unsent = open.values.filter(\.hasUnsentChanges)
        guard !unsent.isEmpty else { return true }
        guard !isQuitting else { return false }
        isQuitting = true
        Task {
            for document in unsent { await document.sync() }
            let left = unsent.filter(\.hasUnsentChanges)
            isQuitting = false
            if !left.isEmpty {
                let alert = Self.unsentAlert(for: left)
                alert.buttons.first?.title = "Quit"
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            mayQuit = true
            // Out of this task, which the quit would otherwise run inside.
            RunLoop.main.perform { NSApp.terminate(nil) }
        }
        return false
    }

    private static func unsentAlert(for documents: [RemoteDocument]) -> NSAlert {
        let names = documents.map { "“\($0.address.name)”" }
            .joined(separator: ", ")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Changes to \(names) haven’t been sent to "
            + "\(documents.first?.address.hostName ?? "")."
        alert.informativeText = "They are kept on this Mac. "
            + "Open the document again, from the recent ones, to send them."
        alert.addButton(withTitle: "OK")
        return alert
    }
}

// MARK: - Notices

extension DocumentNotice {
    static func remote(
        _ status: RemoteDocument.Status, host: String
    ) -> DocumentNotice? {
        switch status {
        case .synced:
            return nil
        case .conflict:
            return Self(
                kind: .remote, level: .warning,
                message: "This file was also changed on \(host). "
                    + "Your changes haven’t been sent.",
                action: Action(title: "Choose Version…", effect: .chooseRemoteVersion))
        case .failed(let detail, let unsent):
            return Self(
                kind: .remote, level: unsent ? .error : .warning,
                message: (unsent
                    ? "Your changes haven’t been sent to \(host): "
                    : "Can’t check \(host) for changes: ") + detail,
                action: Action(title: "Try Again", effect: .syncRemote))
        }
    }
}
