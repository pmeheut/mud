import AppKit
import Foundation
import MudCore
import Testing
@testable import Mud

@MainActor
private func makeEditor(_ text: String) throws -> SourceEditor {
    let url = try makeTempDirectory().appendingPathComponent("note.md")
    try text.write(to: url, atomically: true, encoding: .utf8)
    let editor = SourceEditor(fileURL: url)
    editor.askConflict = { Issue.record("unexpected conflict"); return .cancel }
    editor.askWriteFailed = { error, _ in Issue.record(error); return false }
    editor.begin(with: text)
    return editor
}

@MainActor
private func type(_ text: String, in editor: SourceEditor) {
    editor.textView.insertText(text, replacementRange: editor.textView.selectedRange())
}

/// Presses a key and returns whether the editor claimed it. A key it doesn't
/// claim goes on to AppKit, which types nothing without an active window.
@MainActor
@discardableResult
private func press(
    _ key: String, _ modifiers: NSEvent.ModifierFlags = [], code: UInt16 = 0,
    typed: String? = nil, in editor: SourceEditor
) -> Bool {
    editor.textView.handleKey(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
        windowNumber: 0, context: nil, characters: typed ?? key,
        charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!)
}

private func onDisk(_ editor: SourceEditor) throws -> String {
    String(decoding: try Data(contentsOf: editor.fileURL), as: UTF8.self)
}

@MainActor
@Suite struct SourceEditorSavingTests {
    @Test func savesEditsAndKeepsEverythingElse() throws {
        let editor = try makeEditor("été\r\n\"quoted\" -- x\r\n")
        type("A", in: editor)
        #expect(editor.isDirty)
        #expect(editor.save(reason: .leave))
        #expect(!editor.isDirty)
        #expect(Array(try Data(contentsOf: editor.fileURL))
            == Array("Aété\r\n\"quoted\" -- x\r\n".utf8))
    }

    @Test func anUntouchedFileIsNotRewritten() throws {
        let editor = try makeEditor("same")
        let before = try FileManager.default
            .attributesOfItem(atPath: editor.fileURL.path)[.systemFileNumber] as? Int
        #expect(editor.save(reason: .leave))
        let after = try FileManager.default
            .attributesOfItem(atPath: editor.fileURL.path)[.systemFileNumber] as? Int
        #expect(before == after)
    }

    @Test func undoSurvivesSavingAndComingBack() throws {
        let editor = try makeEditor("one")
        type("X", in: editor)
        #expect(editor.save(reason: .leave))
        editor.begin(with: "Xone")
        editor.textView.undoManager?.undo()
        #expect(editor.text == "one")
        #expect(editor.isDirty)
    }

    @Test func accentSpellingChangeCountsAsAnEdit() throws {
        let editor = try makeEditor("e\u{301}")
        editor.textView.selectAll(nil)
        type("\u{e9}", in: editor)
        #expect(editor.isDirty)
    }

    @Test func aCleanBufferFollowsTheFile() throws {
        let editor = try makeEditor("old")
        editor.diskTextChanged("new")
        #expect(editor.text == "new")
        #expect(!editor.isDirty)
    }

    @Test func anExternalChangeNeverOverwritesEdits() throws {
        let editor = try makeEditor("old")
        var conflicts: [Bool] = []
        editor.onConflictChange = { conflicts.append($0) }
        type("mine ", in: editor)
        editor.diskTextChanged("theirs")
        #expect(editor.text == "mine old")
        #expect(conflicts.last == true)
    }

    @Test(arguments: [
        (SourceEditor.ConflictChoice.cancel, false, "theirs", "mine old"),
        (.keepMine, true, "mine old", "mine old"),
        (.useDisk, true, "theirs", "theirs"),
    ])
    func conflictChoices(
        choice: SourceEditor.ConflictChoice, saved: Bool,
        disk: String, buffer: String
    ) throws {
        let editor = try makeEditor("old")
        type("mine ", in: editor)
        // Written behind the watcher's back: the save itself has to notice.
        try "theirs".write(to: editor.fileURL, atomically: true, encoding: .utf8)
        editor.askConflict = { choice }
        #expect(editor.save(reason: .leave) == saved)
        #expect(try onDisk(editor) == disk)
        #expect(editor.text == buffer)
    }

    @Test func aFailedWriteKeepsTheEdits() throws {
        let editor = try makeEditor("old")
        type("X", in: editor)
        let folder = editor.fileURL.deletingLastPathComponent().path
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: folder)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: folder)
        }
        var asked = false
        editor.askWriteFailed = { _, _ in asked = true; return false }
        #expect(!editor.save(reason: .leave))
        #expect(asked)
        #expect(editor.text == "Xold")
        #expect(editor.isDirty)
    }

    @Test func keepsSymlinksPermissionsAndExtendedAttributes() throws {
        let target = try makeEditor("old").fileURL
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o640], ofItemAtPath: target.path)
        #expect(setxattr(target.path, "user.test", "v", 1, 0, 0) == 0)
        let link = target.deletingLastPathComponent().appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let editor = SourceEditor(fileURL: link)
        editor.begin(with: "old")
        type("X", in: editor)
        #expect(editor.save(reason: .save))
        #expect(try FileManager.default
            .destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8) == "Xold")
        #expect(try FileManager.default.attributesOfItem(
            atPath: target.path)[.posixPermissions] as? Int == 0o640)
        #expect(getxattr(target.path, "user.test", nil, 0, 0, 0) == 1)
    }
}

@MainActor
@Suite(.serialized) struct EditorKeysTests {
    private func cursor(_ editor: SourceEditor) -> NSRange {
        editor.textView.selectedRange()
    }

    @Test func escapeLeaves() throws {
        let editor = try makeEditor("text")
        var left = false
        editor.onExit = { left = true }
        press("\u{1b}", code: 53, in: editor)
        #expect(left)
        #expect(editor.text == "text")
    }

    @Test func spaceTypesASpace() throws {
        let editor = try makeEditor("text")
        #expect(!press(" ", code: 49, in: editor))
    }

    @Test func killLinesThenYank() throws {
        let editor = try makeEditor("one\ntwo\nthree")
        press("k", .control, in: editor)
        #expect(editor.text == "\ntwo\nthree")
        press("k", .control, in: editor)
        press("k", .control, in: editor)
        #expect(editor.text == "\nthree")
        press("y", .control, in: editor)
        #expect(editor.text == "one\ntwo\nthree")
    }

    @Test func markThenMoveThenKillRegion() throws {
        let editor = try makeEditor("one two three")
        press(" ", .control, in: editor)
        press("f", .option, typed: "ƒ", in: editor)
        #expect(cursor(editor) == NSRange(location: 0, length: 3))
        press("w", .control, in: editor)
        #expect(editor.text == " two three")
        #expect(EditorTextView.killBuffer == "one")
    }

    @Test func theRegionCrossesTheMark() throws {
        let editor = try makeEditor("abcdef")
        editor.textView.setSelectedRange(NSRange(location: 3, length: 0))
        press(" ", .control, in: editor)
        editor.textView.doCommand(by: #selector(NSResponder.moveRight(_:)))
        #expect(cursor(editor) == NSRange(location: 3, length: 1))
        editor.textView.doCommand(by: #selector(NSResponder.moveLeft(_:)))
        editor.textView.doCommand(by: #selector(NSResponder.moveLeft(_:)))
        #expect(cursor(editor) == NSRange(location: 2, length: 1))
        press("g", .control, in: editor)
        #expect(cursor(editor) == NSRange(location: 2, length: 0))
    }

    @Test func optionDKillsAWordAndUndoRestoresIt() throws {
        let editor = try makeEditor("one two")
        press("d", .option, typed: "∂", in: editor)
        #expect(editor.text == " two")
        press("/", .control, in: editor)
        #expect(editor.text == "one two")
    }

    @Test func optionStillTypesFrenchKeyboardSymbols() throws {
        let editor = try makeEditor("")
        #expect(!press("5", .option, typed: "[", in: editor))
        #expect(!press("n", .option, typed: "~", in: editor))
    }
}

@Suite struct MarkdownHighlighterTests {
    private func kinds(_ text: String) -> [MarkdownHighlighter.Kind] {
        MarkdownHighlighter.spans(in: text).map(\.kind)
    }

    @Test func colorsBlocks() {
        #expect(kinds("# Title") == [.heading])
        #expect(kinds("#nottitle") == [])
        #expect(kinds("> quote") == [.quote])
        #expect(kinds("- [x] done") == [.marker])
        #expect(kinds("a `b` [c](d)") == [.link, .code])
    }

    @Test func aFenceHidesWhatIsInside() {
        #expect(kinds("````\n# no\n```\n````\n# yes")
            == [.code, .code, .code, .code, .heading])
    }
}

@MainActor
@Suite struct EditModeTests {
    @Test func windowRoundTrip() async throws {
        let url = try makeTempDirectory().appendingPathComponent("note.md")
        try "# Hello\n".write(to: url, atomically: true, encoding: .utf8)
        let controller = DocumentWindowController(url: url)
        controller.model.load()
        let state = controller.state

        state.toggleMode()
        #expect(state.isEditing)
        #expect(state.mode == .down)
        #expect(state.pageMode == .up)
        type("X", in: controller.editor)
        #expect(controller.window?.isDocumentEdited == true)
        controller.editor.onExit?()
        #expect(await pumpUntil { !state.isEditing })
        #expect(state.mode == .up)
        #expect(controller.window?.isDocumentEdited == false)
        #expect(try String(contentsOf: url, encoding: .utf8) == "X# Hello\n")
        guard case .parsed(let parsed) = controller.model.content else {
            Issue.record("no document"); return
        }
        #expect(parsed.markdown == "X# Hello\n")
    }

    @Test func aReadOnlyFileKeepsTheSourcePage() throws {
        let url = try makeTempDirectory().appendingPathComponent("note.md")
        try "x".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o400], ofItemAtPath: url.path)
        let controller = DocumentWindowController(url: url)
        controller.model.load()
        controller.state.toggleMode()
        #expect(!controller.state.isEditing)
        #expect(controller.state.pageMode == .down)
    }
}
