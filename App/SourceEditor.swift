import AppKit
import Combine
import MudCore
import MudPreferences
import SwiftUI

// MARK: - Source Editor

/// The editing session behind one document window: the text view, the text it
/// was last in step with on disk, and the save path. It outlives a trip back
/// to Mark Up, so the undo history and the cursor are still there on the next
/// Space.
final class SourceEditor: NSObject, NSTextViewDelegate {
    enum ConflictChoice { case keepMine, useDisk, cancel }
    /// What a save is part of. Leaving the editor (Escape, closing, quitting)
    /// offers a way out when the file can't be written; plain Save doesn't.
    enum SaveReason { case save, leave }

    let fileURL: URL
    let scrollView = NSScrollView()
    let textView: EditorTextView

    /// Called with the text just written to disk.
    var onSaved: ((String) -> Void)?
    var onDirtyChange: ((Bool) -> Void)?
    /// The file changed on disk under unsaved edits (true), or that has been
    /// settled (false).
    var onConflictChange: ((Bool) -> Void)?
    /// Escape was pressed.
    var onExit: (() -> Void)? {
        get { textView.onExit }
        set { textView.onExit = newValue }
    }

    // Replaced by tests, which can't answer an alert.
    lazy var askConflict: () -> ConflictChoice = { [weak self] in
        self?.runConflictAlert() ?? .cancel
    }
    /// Returns whether to discard the edits. Always false for `.save`.
    lazy var askWriteFailed: (Error, SaveReason) -> Bool = { [weak self] in
        self?.runWriteFailedAlert($0, reason: $1) ?? false
    }

    /// The text of the file as this editor last read or wrote it.
    private(set) var savedText = ""
    private(set) var isDirty = false {
        didSet { if isDirty != oldValue { onDirtyChange?(isDirty) } }
    }

    private let editorUndoManager = UndoManager()
    private var pendingFraction: Double?
    /// The scroll offset the editor opened at.
    private var entryOffset: CGFloat = 0
    private var highlightWork: DispatchWorkItem?
    private var palette = EditorPalette.current(dark: false)

    init(fileURL: URL) {
        self.fileURL = fileURL

        // An explicit TextKit 1 stack: the highlighter colors through
        // `NSLayoutManager` temporary attributes, which never touch the text
        // storage and so never enter the undo history.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        textView = EditorTextView(frame: .zero, textContainer: container)

        super.init()

        textView.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 24, height: 20)
        // This is source text: what is typed is what gets written.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.setAccessibilityLabel("Markdown source")

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        textView.onMoveToWindow = { [weak self] in self?.didEnterWindow() }
        textView.onAppearanceChange = { [weak self] in self?.applyTheme() }
        setZoom(1)
    }

    var text: String { textView.string }

    // MARK: Entering and leaving

    /// Whether this file can be edited here at all.
    var canEdit: Bool {
        fileURL.isEditableDocument
            && CommentController(fileURL: fileURL).isFileWritable
    }

    /// Brings the buffer up to date. An unchanged buffer is left alone, which
    /// is what keeps undo and the cursor across a trip to Mark Up.
    func begin(with diskText: String) {
        diskTextChanged(diskText)
        applyTheme()
    }

    /// Follows the file. With no unsaved edits the buffer takes the new text;
    /// with some, it is kept and the choice is put to the user at save time.
    func diskTextChanged(_ newText: String) {
        guard !Self.same(newText, savedText) else {
            // The file is back to what these edits started from.
            onConflictChange?(false)
            return
        }
        if Self.same(newText, text) {
            savedText = newText
            onConflictChange?(false)
            refreshDirty()
        } else if isDirty {
            onConflictChange?(true)
        } else {
            replaceBuffer(with: newText)
        }
    }

    /// Writes the buffer if it has unsaved edits. Returns false when the edits
    /// are still unsaved and the caller should stay where it is.
    @discardableResult
    func save(reason: SaveReason) -> Bool {
        textView.finishComposition()
        guard isDirty else { return true }
        do {
            if let onDisk = try readDisk(),
               !Self.same(onDisk, savedText), !Self.same(onDisk, text) {
                switch askConflict() {
                case .cancel:
                    return false
                case .useDisk:
                    replaceBuffer(with: onDisk)
                    onConflictChange?(false)
                    onSaved?(onDisk)
                    return true
                case .keepMine:
                    break
                }
            }
            let contents = text
            try write(contents)
            savedText = contents
            refreshDirty()
            onConflictChange?(false)
            onSaved?(contents)
            return true
        } catch {
            guard askWriteFailed(error, reason) else { return false }
            replaceBuffer(with: savedText)
            return true
        }
    }

    /// The file's text, or nil when there is no file any more — saving then
    /// writes it back.
    private func readDisk() throws -> String? {
        do {
            let data = try Data(contentsOf: fileURL)
            guard let text = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            return text
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// Swaps the new contents in, keeping what belongs to the file and not to
    /// its text: permissions, Finder tags, and other extended attributes. A
    /// plain atomic `Data.write` drops the attributes. Goes through a symlink
    /// to the file it names, so the link itself isn't replaced.
    private func write(_ contents: String) throws {
        let files = FileManager.default
        let target = fileURL.resolvingSymlinksInPath()
        let data = Data(contents.utf8)
        guard files.fileExists(atPath: target.path) else {
            try data.write(to: target, options: .atomic)
            return
        }
        let folder = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: target, create: true)
        defer { try? files.removeItem(at: folder) }
        let draft = folder.appendingPathComponent(target.lastPathComponent)
        try data.write(to: draft)
        _ = try files.replaceItemAt(target, withItemAt: draft)
    }

    private func replaceBuffer(with newText: String) {
        let selection = textView.selectedRange()
        let origin = scrollView.contentView.bounds.origin
        textView.string = newText
        savedText = newText
        editorUndoManager.removeAllActions()
        textView.resetEmacsState()
        let length = (newText as NSString).length
        textView.setSelectedRange(
            NSRange(location: min(selection.location, length), length: 0))
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        refreshDirty()
        scheduleHighlight()
    }

    private func refreshDirty() {
        isDirty = !Self.same(text, savedText)
    }

    /// Literal comparison. Swift's `==` calls the composed and decomposed
    /// spellings of an accented letter equal, and they are different bytes.
    private static func same(_ a: String, _ b: String) -> Bool {
        (a as NSString).isEqual(to: b)
    }

    // MARK: Alerts

    private func runConflictAlert() -> ConflictChoice {
        let alert = NSAlert()
        alert.messageText =
            "“\(fileURL.lastPathComponent)” was changed by another application."
        alert.informativeText = "You have unsaved edits, and the file on disk "
            + "is no longer the version you started from."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Keep My Version")
        alert.addButton(withTitle: "Use Version on Disk")
        switch alert.runModal() {
        case .alertSecondButtonReturn: return .keepMine
        case .alertThirdButtonReturn: return .useDisk
        default: return .cancel
        }
    }

    private func runWriteFailedAlert(_ error: Error, reason: SaveReason) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText =
            "“\(fileURL.lastPathComponent)” couldn’t be saved."
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "Keep Editing")
        if reason == .leave { alert.addButton(withTitle: "Discard Changes") }
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: Scrolling

    /// Where the editor is scrolled to, as the page measures it: 0 at the top,
    /// 1 at the bottom.
    var scrollFraction: Double {
        let range = scrollRange
        guard range > 0 else { return 0 }
        return (scrollView.contentView.bounds.origin.y + topInset) / range
    }

    /// The height of the text's top edge hidden under the toolbar. The text at
    /// rest starts below it, so the topmost scroll position is `-topInset`.
    private var topInset: CGFloat { scrollView.contentInsets.top }

    private var scrollRange: CGFloat {
        max(0, textView.frame.height + topInset
            - scrollView.contentView.bounds.height)
    }

    /// The fraction to hand back to the page, or nil if the editor hasn't been
    /// scrolled since it opened and the page's own place still stands.
    var movedFraction: Double? {
        let offset = scrollView.contentView.bounds.origin.y
        return abs(offset - entryOffset) > 1 ? scrollFraction : nil
    }

    /// Opens the editor at the page's place. Waits for the view to be in the
    /// window, since the height depends on the width the lines wrap to.
    func openScrolled(to fraction: Double) {
        pendingFraction = fraction
        applyPendingFraction()
    }

    private func didEnterWindow() {
        textView.window?.makeFirstResponder(textView)
        applyTheme()
        applyPendingFraction()
    }

    private func applyPendingFraction() {
        guard let fraction = pendingFraction, scrollView.window != nil,
              let layout = textView.layoutManager,
              let container = textView.textContainer else { return }
        pendingFraction = nil
        scrollView.window?.layoutIfNeeded()
        layout.ensureLayout(for: container)
        textView.sizeToFit()
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(
            x: 0, y: scrollRange * min(max(fraction, 0), 1) - topInset))
        scrollView.reflectScrolledClipView(clip)
        entryOffset = clip.bounds.origin.y
        moveCursorIntoView(layout: layout, container: container)
    }

    /// Puts the cursor on the first fully visible line if it is off screen, so
    /// typing doesn't jump somewhere the reader wasn't looking.
    private func moveCursorIntoView(
        layout: NSLayoutManager, container: NSTextContainer
    ) {
        var visible = scrollView.contentView.bounds
        visible.origin.y += topInset - textView.textContainerOrigin.y
        visible.size.height -= topInset
        let glyphs = layout.glyphRange(
            forBoundingRectWithoutAdditionalLayout: visible, in: container)
        guard glyphs.length > 0 else { return }
        // The top line may be cut off, and typing in it would scroll.
        var line = NSRange()
        let top = layout.lineFragmentRect(
            forGlyphAt: glyphs.location, effectiveRange: &line).minY
        let first = top < visible.minY && NSMaxRange(line) < NSMaxRange(glyphs)
            ? NSMaxRange(line) : glyphs.location
        let shown = layout.characterRange(
            forGlyphRange: NSRange(
                location: first, length: NSMaxRange(glyphs) - first),
            actualGlyphRange: nil)
        let cursor = textView.selectedRange().location
        guard cursor < shown.location || cursor > NSMaxRange(shown) else { return }
        // The start of a source line, not of a wrapped one: a word typed at a
        // wrap can move up to the line above, which is off screen.
        let paragraph = (text as NSString).lineRange(
            for: NSRange(location: shown.location, length: 0))
        let next = NSMaxRange(paragraph)
        let start = paragraph.location < shown.location && next < NSMaxRange(shown)
            ? next : shown.location
        textView.setSelectedRange(NSRange(location: start, length: 0))
    }

    /// Scrolls to a 1-based source line (an outline click) and puts the cursor
    /// there.
    func goToLine(_ line: Int) {
        let string = text as NSString
        var location = 0
        for _ in 1..<max(line, 1) where location < string.length {
            location = NSMaxRange(
                string.lineRange(for: NSRange(location: location, length: 0)))
        }
        let target = NSRange(location: location, length: 0)
        textView.setSelectedRange(target)
        guard let layout = textView.layoutManager,
              let container = textView.textContainer else { return }
        layout.ensureLayout(for: container)
        let glyph = layout.glyphIndexForCharacter(at: location)
        guard glyph < layout.numberOfGlyphs else {
            textView.scrollRangeToVisible(target)
            return
        }
        let y = layout.lineFragmentRect(
            forGlyphAt: glyph, effectiveRange: nil).minY
        textView.scroll(NSPoint(x: 0, y: y - topInset))
        textView.window?.makeFirstResponder(textView)
    }

    // MARK: Find

    func performFind(_ action: NSTextFinder.Action) {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        textView.performTextFinderAction(sender)
    }

    // MARK: Appearance

    func setZoom(_ level: Double) {
        textView.font = .monospacedSystemFont(ofSize: 13 * level, weight: .regular)
    }

    func applyTheme() {
        let dark = textView.effectiveAppearance
            .bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        palette = EditorPalette.current(dark: dark)
        textView.backgroundColor = palette.background
        scrollView.backgroundColor = palette.background
        textView.textColor = palette.text
        textView.insertionPointColor = palette.text
        highlight()
    }

    /// Past this many UTF-16 units, color after a pause instead of at every
    /// keystroke.
    private static let instantHighlightLimit = 60_000

    private func scheduleHighlight() {
        highlightWork?.cancel()
        guard textView.textStorage?.length ?? 0 > Self.instantHighlightLimit else {
            highlight()
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.highlight() }
        highlightWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func highlight() {
        guard let layout = textView.layoutManager else { return }
        let string = text
        let full = NSRange(location: 0, length: (string as NSString).length)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        for span in MarkdownHighlighter.spans(in: string) {
            layout.addTemporaryAttribute(
                .foregroundColor, value: palette.color(for: span.kind),
                forCharacterRange: span.range)
        }
    }

    // MARK: NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        refreshDirty()
        scheduleHighlight()
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        editorUndoManager
    }
}

// MARK: - Markdown Highlighter

/// Just enough Markdown to color the source. It never has to be right the way
/// the renderer does: a miss is a word in the wrong color.
enum MarkdownHighlighter {
    enum Kind: Equatable { case heading, code, link, quote, marker }
    struct Span: Equatable {
        let range: NSRange
        let kind: Kind
    }

    private static let heading = regex(#"^ {0,3}#{1,6}(?:\s|$)"#)
    private static let fence = regex(#"^ {0,3}(`{3,}|~{3,})"#)
    private static let quote = regex(#"^ {0,3}>"#)
    private static let list = regex(#"^\s*(?:[-*+]|\d{1,9}[.)])(?:\s+\[[ xX]\])?(?=\s)"#)
    private static let link = regex(#"!?\[[^\]\n]*\]\([^)\n]*\)|<https?://[^>\s]+>|https?://[^\s)>]+"#)
    private static let code = regex(#"(`+)(?!`).+?(?<!`)\1(?!`)"#)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are literals above; a bad one is a programming error.
        try! NSRegularExpression(pattern: pattern)
    }

    static func spans(in string: String) -> [Span] {
        let text = string as NSString
        var spans: [Span] = []
        var openFence: String?
        text.enumerateSubstrings(
            in: NSRange(location: 0, length: text.length), options: .byLines
        ) { substring, range, _, _ in
            guard let line = substring, range.length > 0 else { return }
            let ns = line as NSString
            let whole = NSRange(location: 0, length: ns.length)
            func shifted(_ r: NSRange) -> NSRange {
                NSRange(location: range.location + r.location, length: r.length)
            }

            let mark = fence.firstMatch(in: line, range: whole)
                .map { ns.substring(with: $0.range(at: 1)) }
            if let open = openFence {
                spans.append(Span(range: range, kind: .code))
                // A closing fence is the same character, at least as long, and
                // alone on its line.
                if let mark, mark.first == open.first, mark.count >= open.count,
                   line.trimmingCharacters(in: .whitespaces) == mark {
                    openFence = nil
                }
                return
            }
            if let mark {
                openFence = mark
                spans.append(Span(range: range, kind: .code))
                return
            }
            if heading.firstMatch(in: line, range: whole) != nil {
                spans.append(Span(range: range, kind: .heading))
                return
            }
            if quote.firstMatch(in: line, range: whole) != nil {
                spans.append(Span(range: range, kind: .quote))
            } else if let match = list.firstMatch(in: line, range: whole) {
                spans.append(Span(range: shifted(match.range), kind: .marker))
            }
            for match in link.matches(in: line, range: whole) {
                spans.append(Span(range: shifted(match.range), kind: .link))
            }
            // Last, so a link quoted in code reads as code.
            for match in code.matches(in: line, range: whole) {
                spans.append(Span(range: shifted(match.range), kind: .code))
            }
        }
        return spans
    }
}

// MARK: - Palette

/// The editor's colors, read from the same theme stylesheet the page uses.
struct EditorPalette {
    let background: NSColor
    let text: NSColor
    private let heading: NSColor
    private let code: NSColor
    private let link: NSColor
    private let quote: NSColor

    static func current(dark: Bool) -> EditorPalette {
        let css = HTMLTemplate.themeCSS(for: AppState.shared.theme)
        let values = Color.cssProperties(from: css, dark: dark)
        func color(_ name: String, _ fallback: NSColor) -> NSColor {
            values[name].map { NSColor(Color(cssHex: $0)) } ?? fallback
        }
        let text = color("text-color", .textColor)
        return EditorPalette(
            background: color("bg-color", .textBackgroundColor),
            text: text,
            heading: color("heading-color", text),
            code: color("code-fg", text),
            link: color("link-color", .linkColor),
            quote: color("blockquote-color", .secondaryLabelColor))
    }

    func color(for kind: MarkdownHighlighter.Kind) -> NSColor {
        switch kind {
        case .heading: return heading
        case .code: return code
        case .link, .marker: return link
        case .quote: return quote
        }
    }
}

// MARK: - SwiftUI Host

/// Puts the window's `SourceEditor` on screen. The views belong to the editor,
/// not to SwiftUI, so they come back as they were left.
struct SourceEditorView: NSViewRepresentable {
    let editor: SourceEditor
    let zoomLevel: Double
    /// Only here so a theme change reaches `updateNSView`.
    let theme: Theme

    final class Coordinator {
        var zoomLevel: Double?
        var theme: Theme?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView { editor.scrollView }

    func updateNSView(_ view: NSScrollView, context: Context) {
        if context.coordinator.zoomLevel != zoomLevel {
            context.coordinator.zoomLevel = zoomLevel
            editor.setZoom(zoomLevel)
        }
        if context.coordinator.theme != theme {
            context.coordinator.theme = theme
            editor.applyTheme()
        }
    }
}
