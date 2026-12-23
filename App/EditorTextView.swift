import AppKit

/// The text view behind Edit mode: Escape leaves, and the Emacs keys that
/// macOS doesn't already give every text view.
///
/// AppKit supplies Ctrl-A/E/F/B/N/P/D/H/T/O/L/V. Added here: the mark
/// (Ctrl-Space), kill and yank (Ctrl-K, Ctrl-W, Option-W, Option-D, Ctrl-Y),
/// word and document movement on Option (F, B, V, <, >), undo (Ctrl-/),
/// search (Ctrl-S, Ctrl-R), Ctrl-G, and a few Ctrl-X commands.
///
/// Option is claimed only for those letters. Every other Option combination
/// still types its character, which French and other keyboards need for
/// brackets, braces, pipes, and tildes.
final class EditorTextView: NSTextView {
    var onExit: (() -> Void)?
    var onMoveToWindow: (() -> Void)?
    var onAppearanceChange: (() -> Void)?

    /// The kill buffer, shared by every editor window. Separate from the
    /// clipboard, so Ctrl-K doesn't cost you what you copied with Cmd-C.
    private(set) static var killBuffer = ""

    /// Where Ctrl-Space was pressed, while the region is following the cursor.
    private(set) var mark: Int?
    private var afterCtrlX = false
    /// Whether the previous command was a kill, so this one adds to it.
    private var lastWasKill = false

    // MARK: View hooks

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // Next pass: SwiftUI hasn't sized the view yet.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.onMoveToWindow?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    /// Accepts a half-typed accent or input-method composition as it stands.
    func finishComposition() {
        guard hasMarkedText() else { return }
        unmarkText()
        inputContext?.discardMarkedText()
    }

    func resetEmacsState() {
        mark = nil
        afterCtrlX = false
        lastWasKill = false
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        // A composition in progress owns the keyboard, Escape included.
        if !hasMarkedText(), handleKey(event) { return }
        super.keyDown(with: event)
    }

    /// Runs the command bound to `event`, or returns false to leave the key to
    /// AppKit: a character to type, or one of its own bindings.
    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags
            .intersection([.command, .control, .option])
        let wasKill = lastWasKill
        lastWasKill = false

        if event.keyCode == 53, modifiers.isEmpty {  // Escape
            resetEmacsState()
            onExit?()
            return true
        }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if afterCtrlX {
            afterCtrlX = false
            return handleCtrlX(key, control: modifiers == .control)
        }
        switch modifiers {
        case .control: return handleControl(key, wasKill: wasKill)
        case .option: return handleOption(key, wasKill: wasKill)
        default: return false
        }
    }

    private func handleControl(_ key: String, wasKill: Bool) -> Bool {
        switch key {
        case " ", "\0", "@":
            mark = point
            setSelectedRange(NSRange(location: point, length: 0))
        case "g":
            cancelRegion()
        case "k":
            kill(killLineRange(), appending: wasKill)
        case "w":
            guard selectedRange().length > 0 else { NSSound.beep(); break }
            kill(selectedRange(), appending: wasKill)
        case "y":
            yankKillBuffer()
        case "/", "_":
            undoManager?.undo()
        case "s", "r":
            showFind()
        case "x":
            afterCtrlX = true
        default:
            return false
        }
        return true
    }

    private func handleOption(_ key: String, wasKill: Bool) -> Bool {
        switch key {
        case "f": doCommand(by: #selector(moveWordForward(_:)))
        case "b": doCommand(by: #selector(moveWordBackward(_:)))
        case "v": doCommand(by: #selector(pageUp(_:)))
        case "<": doCommand(by: #selector(moveToBeginningOfDocument(_:)))
        case ">": doCommand(by: #selector(moveToEndOfDocument(_:)))
        case "w":
            guard selectedRange().length > 0 else { NSSound.beep(); break }
            Self.killBuffer = selectedText
            cancelRegion()
        case "d":
            mark = nil
            setSelectedRange(NSRange(location: point, length: 0))
            moveWordForwardAndModifySelection(nil)
            kill(selectedRange(), appending: wasKill)
        default:
            return false
        }
        return true
    }

    /// The second key of a Ctrl-X command. An unknown one is swallowed, as
    /// Emacs does, rather than typed.
    private func handleCtrlX(_ key: String, control: Bool) -> Bool {
        switch (key, control) {
        case ("s", true):
            NSApp.sendAction(
                #selector(DocumentWindowController.saveDocument(_:)),
                to: nil, from: self)
        case ("x", true):
            // Swap the two ends of the region.
            if let mark, selectedRange().length > 0 {
                let old = point
                select(from: old, to: mark)
                self.mark = old
            }
        case ("h", false): selectAll(nil)
        case ("u", false): undoManager?.undo()
        case ("g", true): break
        default: NSSound.beep()
        }
        return true
    }

    private func showFind() {
        let sender = NSMenuItem()
        sender.tag = NSTextFinder.Action.showFindInterface.rawValue
        performTextFinderAction(sender)
    }

    // MARK: The mark

    /// The moving end of the selection: the one that isn't the mark.
    private var point: Int {
        let range = selectedRange()
        guard let mark, mark == range.location else { return range.location }
        return NSMaxRange(range)
    }

    private func select(from anchor: Int, to end: Int) {
        setSelectedRange(
            NSRange(location: min(anchor, end), length: abs(anchor - end)),
            affinity: .downstream, stillSelecting: false)
    }

    private func cancelRegion() {
        let end = point
        mark = nil
        setSelectedRange(NSRange(location: end, length: 0))
    }

    /// With the mark set, a movement extends the region instead of dropping
    /// it. The move is made with a bare cursor and the region redrawn from the
    /// mark, so it can cross to the other side of the mark and back.
    override func doCommand(by selector: Selector) {
        guard let anchor = mark else {
            super.doCommand(by: selector)
            return
        }
        guard Self.movements.contains(selector) else {
            mark = nil
            super.doCommand(by: selector)
            return
        }
        setSelectedRange(NSRange(location: point, length: 0))
        super.doCommand(by: selector)
        let end = selectedRange().location
        select(from: anchor, to: end)
        mark = anchor
        scrollRangeToVisible(NSRange(location: end, length: 0))
    }

    private static let movements: Set<Selector> = [
        #selector(moveForward(_:)), #selector(moveBackward(_:)),
        #selector(moveLeft(_:)), #selector(moveRight(_:)),
        #selector(moveUp(_:)), #selector(moveDown(_:)),
        #selector(moveWordForward(_:)), #selector(moveWordBackward(_:)),
        #selector(moveWordLeft(_:)), #selector(moveWordRight(_:)),
        #selector(moveToBeginningOfLine(_:)), #selector(moveToEndOfLine(_:)),
        #selector(moveToLeftEndOfLine(_:)), #selector(moveToRightEndOfLine(_:)),
        #selector(moveToBeginningOfParagraph(_:)),
        #selector(moveToEndOfParagraph(_:)),
        #selector(moveToBeginningOfDocument(_:)),
        #selector(moveToEndOfDocument(_:)),
        #selector(pageUp(_:)), #selector(pageDown(_:)),
    ]

    override func mouseDown(with event: NSEvent) {
        resetEmacsState()
        super.mouseDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        mark = nil
    }

    // MARK: Kill and yank

    private var selectedText: String {
        (string as NSString).substring(with: selectedRange())
    }

    /// From the cursor to the end of the line, or the line break itself when
    /// the cursor is already there.
    private func killLineRange() -> NSRange {
        let text = string as NSString
        let start = point
        var lineEnd = 0, contentsEnd = 0
        text.getLineStart(
            nil, end: &lineEnd, contentsEnd: &contentsEnd,
            for: NSRange(location: start, length: 0))
        let end = start < contentsEnd ? contentsEnd : lineEnd
        return NSRange(location: start, length: end - start)
    }

    private func kill(_ range: NSRange, appending: Bool) {
        guard range.length > 0 else { NSSound.beep(); return }
        let killed = (string as NSString).substring(with: range)
        guard replace(range, with: "") else { return }
        Self.killBuffer = appending ? Self.killBuffer + killed : killed
        lastWasKill = true
    }

    private func yankKillBuffer() {
        guard !Self.killBuffer.isEmpty else { NSSound.beep(); return }
        replace(selectedRange(), with: Self.killBuffer)
    }

    @discardableResult
    private func replace(_ range: NSRange, with text: String) -> Bool {
        // Its own undo step, not folded into the typing around it.
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: text) else {
            return false
        }
        textStorage?.replaceCharacters(
            in: range,
            with: NSAttributedString(string: text, attributes: typingAttributes))
        didChangeText()
        let end = range.location + (text as NSString).length
        setSelectedRange(NSRange(location: end, length: 0))
        scrollRangeToVisible(selectedRange())
        return true
    }
}
