import AppKit
import Testing
@testable import Mud

@MainActor @Suite struct NewDocumentTests {
    @Test func aNewDocumentOpensEmptyInTheEditor() async throws {
        let documents = try #require(
            NSDocumentController.shared as? DocumentController)
        let url = try makeTempDirectory().appendingPathComponent("Nouveau.md")
        try documents.createDocument(at: url)
        let controller = try #require(NSApp.windows.lazy
            .compactMap { $0.windowController as? DocumentWindowController }
            .first { $0.fileURL == url })
        defer { controller.window?.close() }
        #expect(await pumpUntil(timeout: 5) { controller.state.isEditing })
        #expect(await pumpUntil {
            controller.window?.firstResponder === controller.editor.textView
        })
        controller.editor.textView.insertText(
            "# Été\n", replacementRange: NSRange(location: 0, length: 0))
        #expect(controller.editor.save(reason: .save))
        #expect(try String(contentsOf: url, encoding: .utf8) == "# Été\n")
    }

    @Test func aDocumentReplacesTheStartWindow() async throws {
        let documents = try #require(
            NSDocumentController.shared as? DocumentController)
        documents.showStartWindow()
        func startIsUp() -> Bool {
            NSApp.windows.contains {
                $0.isVisible && $0.windowController is StartWindowController
            }
        }
        #expect(startIsUp())
        let url = try makeTempDirectory().appendingPathComponent("a.md")
        try "# A\n".write(to: url, atomically: true, encoding: .utf8)
        documents.openDocument(withContentsOf: url, display: true) { _, _, _ in }
        #expect(!startIsUp())
        NSApp.windows.first {
            ($0.windowController as? DocumentWindowController)?.fileURL == url
        }?.close()
        await pump()
    }
}
