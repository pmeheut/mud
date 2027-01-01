import SwiftUI
import UniformTypeIdentifiers
import MudPreferences

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Suppress system Edit menu items irrelevant for a read-only app
        UserDefaults.standard.set(true, forKey: "NSDisabledDictationMenuItem")
        UserDefaults.standard.set(true, forKey: "NSDisabledCharacterPaletteMenuItem")

        // Install our custom document controller before anything else
        _ = DocumentController()

        // Take back the folder grants the reader has made, before any document
        // opens, so a document's local images are readable the first time it
        // renders rather than after a reload.
        AssetAccessStore.shared.resolveSavedGrants()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // F3 / F4 / F6 as secondary shortcuts for Sidebar / Find / Lighting
        // (Cmd-Ctrl-S / Cmd-F / Cmd-L are primary)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 99 {  // F3
                NSApp.sendAction(
                    #selector(NSSplitViewController.toggleSidebar(_:)),
                    to: nil, from: nil
                )
                return nil
            }
            if event.keyCode == 118 {  // F4
                NSApp.sendAction(
                    #selector(DocumentWindowController.performFindAction(_:)),
                    to: nil, from: nil
                )
                return nil
            }
            if event.keyCode == 97 {  // F6
                NSApp.sendAction(
                    #selector(DocumentWindowController.toggleLighting(_:)),
                    to: nil, from: nil
                )
                return nil
            }
            return event
        }

        // Strip AutoFill whenever the system adds it to the Edit menu
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(menuDidAddItem(_:)),
            name: NSMenu.didAddItemNotification,
            object: nil
        )

        // If no documents were opened, show the bundled HUMANS.md on first
        // launch, or the start window on subsequent launches.
        DispatchQueue.main.async {
            guard !isRunningTests else { return }
            if NSApp.windows.filter({ $0.isVisible }).isEmpty {
                if Self.isFirstLaunch() {
                    self.openBundledReadme()
                } else {
                    self.showStartWindow()
                }
            }
        }
    }

    /// Saves every window's unsaved edits; one that can't be saved, or a
    /// conflict the user backs out of, stops the quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for window in sender.windows {
            guard let controller = window.windowController
                    as? DocumentWindowController else { continue }
            if !controller.editor.save(reason: .leave) { return .terminateCancel }
        }
        return RemoteDocuments.shared.readyToQuit() ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // A test closing its window would end the run for the others.
        !isRunningTests
            && (NSDocumentController.shared as? DocumentController)?.hasOpenedDocument == true
            && AppState.shared.quitOnClose
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme == "mudedit" {
                if let link = RelayLink(url.absoluteString) {
                    (NSDocumentController.shared as? DocumentController)?
                        .openLink(link)
                }
                continue
            }
            NSDocumentController.shared.openDocument(
                withContentsOf: url,
                display: true
            ) { _, _, _ in }
        }
    }

    /// The web address of a link, which macOS gives straight to the app when it
    /// is signed for that server's domain.
    func application(
        _ application: NSApplication, continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL,
              let link = RelayLink(url.absoluteString) else { return false }
        (NSDocumentController.shared as? DocumentController)?.openLink(link)
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showStartWindow()
        }
        return true
    }

    // String matching on system menu titles is English-only.
    // TODO: revisit when adding localization support.
    @objc private func menuDidAddItem(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu,
              let title = menu.supermenu?.items.first(where: { $0.submenu == menu })?.title,
              title == "Edit" || title == "View" else { return }
        // Hide rather than remove — SwiftUI tracks item indices internally
        // and removing items causes index-out-of-bounds crashes on update.
        for item in menu.items {
            if item.title.localizedCaseInsensitiveContains("autofill") ||
               item.title.localizedCaseInsensitiveContains("full screen") {
                item.isHidden = true
            }
        }
    }

    private static func isFirstLaunch() -> Bool {
        if MudPreferences.shared.hasLaunched { return false }
        MudPreferences.shared.hasLaunched = true
        return true
    }

    private func openBundledReadme() {
        DocumentController.openBundledDocument("HUMANS", subdirectory: "Doc")
    }

    private func showStartWindow() {
        (NSDocumentController.shared as? DocumentController)?.showStartWindow()
    }
}

// MARK: - Test Host

// The Mud Tests target hosts inside Mud.app (@testable import Mud), so the
// app's launch path still runs under Cmd+U. Without this guard it would show
// the start window, and mark UserDefaults.standard.hasLaunched true — the same domain the real
// app uses on this machine.
let isRunningTests = ProcessInfo.processInfo.environment["XCTestSessionIdentifier"] != nil
