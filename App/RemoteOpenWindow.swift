import AppKit
import Combine
import SwiftUI

// MARK: - Browser

/// The state behind the Open Remote window: a typed address, and what is in the
/// folder it has reached. Completion works as Emacs's does: Tab extends the
/// name, Return goes into a folder or opens a file.
@MainActor final class RemoteBrowser: ObservableObject {
    struct Row: Hashable {
        let title: String
        let isFolder: Bool
        /// What the field holds once this row is taken.
        let text: String
    }

    @Published var text: String { didSet { if text != oldValue { textChanged() } } }
    @Published private(set) var rows: [Row] = []
    @Published var selection: Row?
    @Published private(set) var isBusy = false
    @Published private(set) var message: String?

    /// Called with the working copy to open.
    var onOpen: (URL) -> Void = { _ in }

    private let documents: RemoteDocuments
    private let hosts: [String]
    private let defaultHost: String?
    private var listings: [RemoteAddress: [RemoteFiles.Entry]] = [:]
    /// A host that failed isn't asked again, nor its password, until Return.
    private var failedHosts = Set<String>()
    private var loading: Task<Void, Never>?

    init(documents: RemoteDocuments, hosts: [String], lastFolder: String?) {
        self.documents = documents
        self.hosts = hosts
        defaultHost = lastFolder.flatMap { RemoteAddress($0)?.host } ?? hosts.first
        text = lastFolder ?? ""
        textChanged()
    }

    /// The folder typed so far and the start of a name in it. Nil until a host
    /// is complete.
    private var place: (folder: RemoteAddress, partial: String)? {
        guard let address = RemoteAddress(text, defaultHost: defaultHost),
              let slash = address.path.lastIndex(of: "/") else { return nil }
        return (address.with(path: String(address.path[...slash])),
                String(address.path[address.path.index(after: slash)...]))
    }

    private func textChanged() {
        loading?.cancel()
        isBusy = false
        message = nil
        if RelayLink(text) != nil { return show([]) }
        guard let place else {
            show(hosts.filter { text.isEmpty || $0.hasPrefix(text) }.map {
                Row(title: $0, isFolder: true, text: $0 + ":~/")
            })
            return
        }
        if listings[place.folder] != nil {
            filter()
            return
        }
        show([])
        guard !failedHosts.contains(place.folder.host) else { return }
        loading = Task {
            // Not a request per letter typed or pasted.
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await load(place.folder)
        }
    }

    private func load(_ folder: RemoteAddress) async {
        isBusy = true
        do {
            let listing = try await documents.files.list(folder, interactive: true)
            listings[folder] = listing.entries
            failedHosts.remove(folder.host)
            guard place?.folder == folder else { return }
            isBusy = false
            filter()
        } catch {
            if case RemoteError.connection = error { failedHosts.insert(folder.host) }
            guard place?.folder == folder else { return }
            isBusy = false
            message = error.localizedDescription
        }
    }

    private func filter() {
        guard let (folder, partial) = place, let entries = listings[folder] else { return }
        let start = folder.display
        show(entries.filter {
            ($0.isFolder || Self.isText($0.name))
                && (partial.isEmpty
                    ? !$0.name.hasPrefix(".")
                    : $0.name.lowercased().hasPrefix(partial.lowercased()))
        }.map {
            Row(title: $0.name, isFolder: $0.isFolder,
                text: start + $0.name + ($0.isFolder ? "/" : ""))
        })
    }

    private func show(_ new: [Row]) {
        rows = new
        selection = nil
    }

    private static func isText(_ name: String) -> Bool {
        ["md", "markdown", "mkd", "txt"].contains(
            (name as NSString).pathExtension.lowercased())
    }

    // MARK: Keys

    func moveSelection(by step: Int) {
        guard !rows.isEmpty else { return }
        let index = selection.flatMap(rows.firstIndex(of:))
        let next = index.map { $0 + step } ?? (step > 0 ? 0 : rows.count - 1)
        selection = rows[min(max(next, 0), rows.count - 1)]
    }

    /// Tab: as much of the name as the matches share.
    func complete() {
        if let selection { return take(selection) }
        guard let first = rows.first else { return }
        guard rows.count > 1 else { return take(first) }
        let shared = rows.dropFirst().reduce(first.text) {
            $0.commonPrefix(with: $1.text, options: .caseInsensitive)
        }
        if shared.count > text.count || place != nil && shared.lowercased()
            .hasPrefix(text.lowercased()) { text = shared }
    }

    private func take(_ row: Row) { text = row.text }

    /// Return, or a click on `row`.
    func accept(_ row: Row? = nil) {
        if let row = row ?? selection {
            text = row.text
            if row.isFolder { return }
        }
        if let link = RelayLink(text) {
            message = nil
            return open { try await self.documents.fetch(link) }
        }
        guard let address = RemoteAddress(text, defaultHost: defaultHost)
                ?? RemoteAddress(host: text, path: "") else {
            message = "Type a host and a path, as in mac.local:~/notes.md"
            return
        }
        failedHosts.remove(address.host)
        loading?.cancel()
        message = nil
        guard !address.path.hasSuffix("/") else {
            if place == nil { text = address.display }
            loading?.cancel()
            loading = Task { await load(address) }
            return
        }
        open(orBrowse: address) { try await self.documents.fetch(address) }
    }

    private func open(
        orBrowse address: RemoteAddress? = nil,
        fetch: @escaping () async throws -> URL
    ) {
        loading?.cancel()
        isBusy = true
        let typed = text
        loading = Task {
            do {
                let url = try await fetch()
                guard text == typed else { return }
                isBusy = false
                onOpen(url)
            } catch {
                guard text == typed else { return }
                isBusy = false
                if let address, error as? RemoteError == .isFolder {
                    text = address.display + "/"
                } else {
                    message = error.localizedDescription
                }
            }
        }
    }

    func cancel() { loading?.cancel() }

    // MARK: Known hosts

    /// The names in `~/.ssh/config`, patterns left out.
    nonisolated static func hosts(inConfig config: String) -> [String] {
        config.split(whereSeparator: \.isNewline).flatMap { line -> [String] in
            let words = line.split(whereSeparator: { $0.isWhitespace || $0 == "=" })
            guard words.first?.lowercased() == "host" else { return [] }
            return words.dropFirst().map(String.init)
                .filter { !$0.contains(where: "*?!".contains) }
        }
    }
}

// MARK: - Window

final class RemoteOpenWindowController: NSWindowController, NSWindowDelegate {
    private static let lastFolderKey = "RemoteLastFolder"
    private let browser: RemoteBrowser

    init() {
        let config = try? String(
            contentsOf: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".ssh/config"), encoding: .utf8)
        browser = RemoteBrowser(
            documents: .shared, hosts: RemoteBrowser.hosts(inConfig: config ?? ""),
            lastFolder: UserDefaults.standard.string(forKey: Self.lastFolderKey))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Open Remote"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        window.contentViewController = NSHostingController(
            rootView: RemoteOpenView(browser: browser))
        window.contentMinSize = NSSize(width: 420, height: 260)
        window.setContentSize(NSSize(width: 560, height: 400))
        window.center()
        browser.onOpen = { [weak self] url in
            if let address = RemoteMirror.address(for: url),
               address.relayMachine == nil {
                UserDefaults.standard.set(
                    address.with(path: address.folder == "/"
                        ? "/" : address.folder + "/").display,
                    forKey: Self.lastFolderKey)
            }
            NSDocumentController.shared.openDocument(
                withContentsOf: url, display: true) { _, _, _ in }
            self?.close()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) { browser.cancel() }
}

struct RemoteOpenView: View {
    @ObservedObject var browser: RemoteBrowser

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                AddressField(browser: browser)
                ProgressView()
                    .controlSize(.small)
                    .opacity(browser.isBusy ? 1 : 0)
                Button("Open") { browser.accept() }
            }
            .padding(14)
            Divider()
            if let message = browser.message {
                Text(message)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
            Divider()
            Text("host:path over SSH, or a link. Tab completes, Return opens.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
    }

    private var list: some View {
        ScrollViewReader { scroll in
            List(browser.rows, id: \.self, selection: $browser.selection) { row in
                Label(row.title, systemImage: row.isFolder ? "folder" : "doc.text")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { browser.accept(row) })
            }
            .onChange(of: browser.selection) { _, row in
                if let row { scroll.scrollTo(row) }
            }
        }
    }
}

/// An AppKit field, for the keys a SwiftUI one keeps to itself: Tab, the
/// arrows, and Escape.
private struct AddressField: NSViewRepresentable {
    @ObservedObject var browser: RemoteBrowser

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let browser: RemoteBrowser
        init(browser: RemoteBrowser) { self.browser = browser }

        @MainActor func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            browser.text = field.stringValue
        }

        @MainActor func control(
            _ control: NSControl, textView: NSTextView, doCommandBy command: Selector
        ) -> Bool {
            switch command {
            case #selector(NSResponder.insertTab(_:)): browser.complete()
            case #selector(NSResponder.moveDown(_:)): browser.moveSelection(by: 1)
            case #selector(NSResponder.moveUp(_:)): browser.moveSelection(by: -1)
            case #selector(NSResponder.insertNewline(_:)): browser.accept()
            case #selector(NSResponder.cancelOperation(_:)): control.window?.close()
            default: return false
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(browser: browser) }

    func makeNSView(context: Context) -> NSTextField {
        let field = Field()
        field.delegate = context.coordinator
        field.placeholderString = "mac.local:~/notes.md"
        field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        field.lineBreakMode = .byTruncatingHead
        field.setAccessibilityLabel("Remote address")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        guard field.stringValue != browser.text else { return }
        field.stringValue = browser.text
        // Setting the text selects it all; the next letter belongs at the end.
        field.currentEditor()?.selectedRange = NSRange(
            location: (browser.text as NSString).length, length: 0)
    }
}
