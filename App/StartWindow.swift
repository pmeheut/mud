import AppKit
import MudCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Start window

/// What Mud shows when it is started, or clicked in the Dock, with no document
/// open: the recent documents, and the ways to open or create one.
///
/// Closing it without opening anything quits, as cancelling the open panel it
/// replaces did, unless a document has been open and the "Quit when last window
/// closes" setting is off.
final class StartWindowController: NSWindowController, NSWindowDelegate {
    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable,
                        .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = Self.appName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: StartView(
            recents: NSDocumentController.shared.recentDocumentURLs))
        window.contentMinSize = NSSize(width: 520, height: 320)
        window.setContentSize(NSSize(width: 640, height: 420))
        window.center()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Mud"
    }

    /// The reader closing the window, as opposed to `close()` when a document
    /// takes its place.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let documents = NSDocumentController.shared as? DocumentController
        // A document window that is only minimized still counts.
        let hasDocument = NSApp.windows.contains {
            ($0.isVisible || $0.isMiniaturized)
                && $0.windowController is DocumentWindowController
        }
        if !hasDocument,
           documents?.hasOpenedDocument != true || AppState.shared.quitOnClose {
            deferMutation { NSApp.terminate(nil) }
        }
        return true
    }
}

// MARK: - View

struct StartView: View {
    let recents: [URL]
    @State private var selection: URL?
    @FocusState private var listFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            actions
                .frame(width: 220)
                .frame(maxHeight: .infinity)
            Divider()
            recentList
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .dropDestination(for: URL.self) { urls, _ in
            urls.forEach(Self.open)
            return !urls.isEmpty
        }
        .onAppear {
            // The last document is one Return away.
            selection = recents.first
            listFocused = true
        }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 88, height: 88)
                .accessibilityHidden(true)
            Text(StartWindowController.appName)
                .font(.title2.weight(.semibold))
                .padding(.bottom, 12)
            Button { DocumentController.createDocument() } label: {
                Label("New Document…", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity)
            }
            .help("⌘N")
            Button { DocumentController.showOpenPanel() } label: {
                Label("Open…", systemImage: "folder")
                    .frame(maxWidth: .infinity)
            }
            .help("⌘O")
            if !isSandboxed {
                Button { DocumentController.showRemoteOpenWindow() } label: {
                    Label("Open Remote…", systemImage: "network")
                        .frame(maxWidth: .infinity)
                }
                .help("⇧⌘O")
            }
        }
        .controlSize(.large)
        .padding(24)
    }

    @ViewBuilder private var recentList: some View {
        if recents.isEmpty {
            Text("No Recent Documents")
                .foregroundStyle(.secondary)
        } else {
            List(recents, id: \.self, selection: $selection) { url in
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                        .resizable()
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(MarkdownFolder.displayName(for: url))
                        Text(Self.folder(of: url))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .help(RemoteMirror.address(for: url)?.display ?? url.path)
                // One click opens: there is nothing else to do with a row.
                .simultaneousGesture(TapGesture().onEnded { Self.open(url) })
            }
            .focused($listFocused)
            .onKeyPress(.return) {
                guard let selection else { return .ignored }
                deferMutation { Self.open(selection) }
                return .handled
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                Text("Recent Documents")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(EdgeInsets(top: 16, leading: 18, bottom: 6, trailing: 18))
            }
        }
    }

    static func folder(of url: URL) -> String {
        if let address = RemoteMirror.address(for: url) {
            return "\(address.hostName):\(address.folder)"
        }
        return (url.deletingLastPathComponent().path as NSString)
            .abbreviatingWithTildeInPath
    }

    private static func open(_ url: URL) {
        NSDocumentController.shared.openDocument(
            withContentsOf: url, display: true) { _, _, _ in }
    }
}
