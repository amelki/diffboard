import AppKit
import SwiftUI

/// One open file: what is on disk, what is in the editor, and autosave in between.
@Observable
@MainActor
final class FileEditorModel {
    enum Status: Equatable {
        case loading
        case clean
        case edited
        case saved(Date)
        case conflict          // changed on disk while there are unsaved edits
        case unsupported(String)
        case failed(String)
    }

    let path: String
    private(set) var text = ""
    private(set) var status: Status = .loading
    /// Bumped when the text changes from disk, so the text view replaces its content.
    private(set) var revision = 0

    private var base = Data()          // disk content the edits started from
    private var baseModified: Date?
    private var dirty = false
    private var saveTask: Task<Void, Never>?

    static let maxEditableBytes = 3 << 20
    static let autosaveDelay: Duration = .milliseconds(600)
    private static var open = NSHashTable<FileEditorModel>.weakObjects()

    /// The worktree the file belongs to; a file whose real location is outside it (a symlink
    /// leaving the repo) is shown read-only.
    let root: String?

    init(path: String, root: String? = nil) {
        self.path = path
        self.root = root
        Self.open.add(self)
        load()
    }

    /// Where the file really is, if that is outside its worktree.
    private func escapesRoot() -> String? {
        guard let root else { return nil }
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        return real.hasPrefix(realRoot + "/") ? nil : real
    }

    var isEditable: Bool {
        switch status {
        case .unsupported, .failed, .loading: return false
        default: return true
        }
    }

    // MARK: Disk

    private func modificationDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    func load() {
        if let target = escapesRoot() {
            status = .unsupported("Link to a file outside this repository (\(target.tildePath)), not editable here")
            return
        }
        // Check the size before reading anything.
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
        guard size <= Self.maxEditableBytes else {
            status = .unsupported("File too large to edit here (\(size / 1024) KB)")
            return
        }
        guard let data = FileManager.default.contents(atPath: path) else {
            status = .failed("Cannot read the file")
            return
        }
        guard data.count <= Self.maxEditableBytes else {
            status = .unsupported("File too large to edit here (\(data.count / 1024) KB)")
            return
        }
        guard let string = String(data: data, encoding: .utf8) else {
            status = .unsupported("Binary or non-UTF-8 file")
            return
        }
        base = data
        baseModified = modificationDate()
        text = string
        dirty = false
        revision += 1
        status = .clean
    }

    /// Called every few seconds: picks up a session's edits when nothing is pending here.
    func reloadIfChangedOnDisk() {
        guard status != .loading, modificationDate() != baseModified else { return }
        guard let data = FileManager.default.contents(atPath: path), data != base else {
            baseModified = modificationDate()
            return
        }
        if dirty {
            status = .conflict
        } else {
            load()
        }
    }

    // MARK: Editing

    func userEdited(_ newText: String) {
        guard newText != text || dirty else { return }
        text = newText
        dirty = true
        if status != .conflict { status = .edited }
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.autosaveDelay)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    /// Writes the edits, unless the file changed on disk since they started.
    func save(force: Bool = false) {
        saveTask?.cancel()
        guard dirty else { return }
        if !force {
            let onDisk = FileManager.default.contents(atPath: path)
            if onDisk != base {
                status = .conflict
                return
            }
        }
        let data = Data(text.utf8)
        if let target = escapesRoot() {
            status = .failed("Not saved: the file is now a link to \(target.tildePath)")
            return
        }
        do {
            // In place (not atomic): keeps the file's permissions, inode and extended attributes.
            // O_NOFOLLOW: never write through a symlink swapped in since the check above.
            let fd = Darwin.open(path, O_WRONLY | O_TRUNC | O_NOFOLLOW)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            base = data
            baseModified = modificationDate()
            dirty = false
            status = .saved(Date())
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func keepMine() { save(force: true) }

    func takeDisk() {
        saveTask?.cancel()
        load()
    }

    static func saveAll() {
        for model in open.allObjects { model.save() }
    }

    /// `Diffboard --test-editor`: autosave, reload from disk and conflict, on a temp file.
    static func selfTest() async {
        let path = NSTemporaryDirectory() + "diffboard-editor-test.txt"
        func disk() -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "<missing>" }
        func check(_ name: String, _ ok: Bool) { print((ok ? "PASS " : "FAIL ") + name) }
        try? "one\n".write(toFile: path, atomically: false, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)

        let model = FileEditorModel(path: path)
        check("loads the file", model.text == "one\n" && model.status == .clean)

        model.userEdited("one\ntwo\n")
        check("not written before the delay", disk() == "one\n")
        try? await Task.sleep(for: .milliseconds(900))
        check("autosaved after the delay", disk() == "one\ntwo\n")
        if case .saved = model.status { check("status saved", true) } else { check("status saved", false) }
        let perms = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int
        check("keeps the file's permissions", perms == 0o755)

        try? await Task.sleep(for: .milliseconds(1100))  // mtime granularity
        try? "one\ntwo\nthree (session)\n".write(toFile: path, atomically: false, encoding: .utf8)
        model.reloadIfChangedOnDisk()
        check("reloads a disk change when nothing is pending", model.text == "one\ntwo\nthree (session)\n")

        try? await Task.sleep(for: .milliseconds(1100))
        model.userEdited("one\ntwo\nthree (session)\nfour (me)\n")
        try? "one\ntwo\nthree (session)\nfour (session)\n".write(toFile: path, atomically: false, encoding: .utf8)
        try? await Task.sleep(for: .milliseconds(900))
        check("does not overwrite a newer disk version", disk().hasSuffix("four (session)\n"))
        check("reports the conflict", model.status == .conflict)

        model.keepMine()
        check("Keep Mine writes the edits", disk().hasSuffix("four (me)\n"))

        model.userEdited("discarded\n")
        model.save()  // what ⌘S / switching file / quitting does
        check("explicit save writes at once", disk() == "discarded\n")
        try? FileManager.default.removeItem(atPath: path)
    }
}

// MARK: - View

struct FileEditorView: View {
    @Environment(Store.self) private var store
    @State private var model: FileEditorModel
    let tick: Int

    init(path: String, root: String?, tick: Int) {
        _model = State(initialValue: FileEditorModel(path: path, root: root))
        self.tick = tick
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.status == .conflict {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                    Text("The file changed on disk while you were editing it.")
                        .font(.callout)
                    Spacer()
                    Button("Keep Mine") { model.keepMine() }
                    Button("Load Disk Version") { model.takeDisk() }
                }
                .padding(8)
                .background(Theme.warning.opacity(0.12))
                Divider()
            }
            switch model.status {
            case .unsupported(let why), .failed(let why):
                ContentUnavailableView(why, systemImage: "doc.questionmark")
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            default:
                CodeTextView(text: model.text, revision: model.revision, editable: model.isEditable,
                             language: Language.forPath(model.path),
                             jump: store.lineJump?.path == model.path ? store.lineJump : nil,
                             onJumped: { if store.lineJump?.path == model.path { store.lineJump = nil } }) { model.userEdited($0) }
            }
        }
        .onChange(of: tick) { model.reloadIfChangedOnDisk() }
        .onDisappear { model.save() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in model.save() }
        .background {
            // ⌘S saves right away (autosave does it anyway).
            Button("Save") { model.save() }
                .keyboardShortcut("s")
                .hidden()
        }
        .preference(key: EditorStatusKey.self, value: EditorStatus(model.status))
    }
}

/// What the header shows next to the file name.
struct EditorStatus: Equatable {
    let label: String
    let color: Color

    init(_ status: FileEditorModel.Status) {
        switch status {
        case .loading: (label, color) = ("", .secondary)
        case .clean: (label, color) = ("", .secondary)
        case .edited: (label, color) = ("Edited", Theme.warning)
        case .saved: (label, color) = ("Saved", Theme.added)
        case .conflict: (label, color) = ("Conflict", Theme.conflict)
        case .unsupported: (label, color) = ("Read-only", .secondary)
        case .failed: (label, color) = ("Not saved", Theme.conflict)
        }
    }

    init() { (label, color) = ("", .secondary) }
}

struct EditorStatusKey: PreferenceKey {
    static let defaultValue = EditorStatus()
    static func reduce(value: inout EditorStatus, nextValue: () -> EditorStatus) { value = nextValue() }
}

// MARK: - NSTextView

struct CodeTextView: NSViewRepresentable {
    let text: String
    let revision: Int
    let editable: Bool
    let language: Language?
    var jump: LineJump? = nil
    var onJumped: () -> Void = {}
    let onEdit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onEdit: onEdit, language: language) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let textView = scroll.documentView as! NSTextView
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = .textColor
        textView.backgroundColor = NSColor(Theme.editorBackground)
        scroll.backgroundColor = NSColor(Theme.editorBackground)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        // No wrapping, like an IDE.
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.hasHorizontalScroller = true

        let ruler = LineNumberRuler(textView: textView)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true

        textView.string = text
        textView.isEditable = editable
        textView.delegate = context.coordinator
        context.coordinator.revision = revision
        context.coordinator.highlightAll(textView)
        ruler.textChanged()
        context.coordinator.apply(jump, to: textView, done: onJumped)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let textView = scroll.documentView as! NSTextView
        context.coordinator.onEdit = onEdit
        textView.isEditable = editable
        defer { context.coordinator.apply(jump, to: textView, done: onJumped) }
        // Replace the content only when it came from disk, keeping the caret and scroll position.
        guard context.coordinator.revision != revision else { return }
        context.coordinator.revision = revision
        guard textView.string != text else { return }
        let selection = textView.selectedRange()
        let origin = scroll.contentView.bounds.origin
        textView.string = text
        let length = (text as NSString).length
        textView.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
        context.coordinator.highlightAll(textView)
        (scroll.verticalRulerView as? LineNumberRuler)?.textChanged()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onEdit: (String) -> Void
        var revision = -1
        let language: Language?
        private var pendingFullPass: DispatchWorkItem?
        /// Above this, only the edited lines are recolored (block comments may lag until reload).
        static let fullPassLimit = 150_000
        /// Above this, no coloring at all.
        static let highlightLimit = 1_500_000

        init(onEdit: @escaping (String) -> Void, language: Language?) {
            self.onEdit = onEdit
            self.language = language
        }

        private var appliedJump: UUID?

        /// Puts the caret at the start of the line (or of the file), scrolls to it and focuses the
        /// editor, once the view is in its window.
        func apply(_ jump: LineJump?, to textView: NSTextView, done: @escaping () -> Void) {
            guard let jump, jump.id != appliedJump else { return }
            appliedJump = jump.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak textView] in
                guard let textView else { return }
                let string = textView.string as NSString
                var location = 0
                if let line = jump.line {
                    var current = 1
                    while current < line, location < string.length {
                        let next = string.lineRange(for: NSRange(location: location, length: 0))
                        location = NSMaxRange(next)
                        current += 1
                    }
                    location = min(location, string.length)
                }
                let range = NSRange(location: location, length: 0)
                textView.window?.makeFirstResponder(textView)
                textView.setSelectedRange(range)
                if jump.line != nil {
                    textView.layoutManager?.ensureLayout(for: textView.textContainer!)
                    // The line a third of the way down, not glued to the bottom edge.
                    if let layout = textView.layoutManager, let container = textView.textContainer,
                       let clip = textView.enclosingScrollView?.contentView {
                        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                        let y = max(0, rect.minY - clip.bounds.height / 3)
                        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
                        textView.enclosingScrollView?.reflectScrolledClipView(clip)
                    } else {
                        textView.scrollRangeToVisible(range)
                    }
                    textView.showFindIndicator(for: string.lineRange(for: range))
                }
                done()
            }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            onEdit(textView.string)
            (textView.enclosingScrollView?.verticalRulerView as? LineNumberRuler)?.textChanged()
            // The edited lines right away, the whole file a moment later (multi-line strings, comments).
            highlight(textView, range: (textView.string as NSString).lineRange(for: textView.selectedRange()))
            pendingFullPass?.cancel()
            guard (textView.string as NSString).length <= Self.fullPassLimit else { return }
            let work = DispatchWorkItem { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.highlightAll(textView)
            }
            pendingFullPass = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }

        func highlightAll(_ textView: NSTextView) {
            let length = (textView.string as NSString).length
            highlight(textView, range: NSRange(location: 0, length: length))
        }

        func highlight(_ textView: NSTextView, range: NSRange) {
            guard let language, let storage = textView.textStorage else { return }
            let string = storage.string as NSString
            guard string.length <= Self.highlightLimit, range.length > 0 else { return }
            let r = string.lineRange(for: range)
            storage.beginEditing()
            storage.addAttribute(.foregroundColor, value: NSColor.textColor, range: r)
            language.tokens(in: string, range: r) { token, kind in
                storage.addAttribute(.foregroundColor, value: SyntaxTheme.color(kind), range: token)
            }
            storage.endEditing()
            textView.typingAttributes[.foregroundColor] = NSColor.textColor
        }
    }
}

/// Line numbers in the gutter of an unwrapped NSTextView.
final class LineNumberRuler: NSRulerView {
    private weak var textView: NSTextView?
    private var lineStarts: [Int] = [0]
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 40
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification,
                                               object: textView.enclosingScrollView?.contentView)
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func redraw() { needsDisplay = true }

    func textChanged() {
        guard let string = textView?.string else { return }
        var starts = [0]
        for (i, unit) in string.utf16.enumerated() where unit == 10 { starts.append(i + 1) }
        lineStarts = starts
        let digits = max(3, String(starts.count).count)
        let thickness = CGFloat(digits) * 7 + 14
        if abs(ruleThickness - thickness) > 0.5 { ruleThickness = thickness }
        needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layout = textView.layoutManager, let container = textView.textContainer else { return }
        NSColor(Theme.gutterBackground).setFill()
        bounds.fill()
        NSColor(Theme.hairline).setFill()
        NSRect(x: bounds.maxX - 0.5, y: bounds.minY, width: 0.5, height: bounds.height).fill()
        let visible = textView.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]
        let inset = textView.textContainerInset.height
        // First line at or before the first visible character.
        var line = max(0, (lineStarts.lastIndex { $0 <= chars.location }) ?? 0)
        let length = (textView.string as NSString).length
        while line < lineStarts.count {
            let start = lineStarts[line]
            if start > NSMaxRange(chars) { break }
            let rectY: CGFloat
            if start >= length {
                rectY = layout.extraLineFragmentRect.minY
            } else {
                let glyph = layout.glyphIndexForCharacter(at: start)
                rectY = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            }
            let y = convert(NSPoint(x: 0, y: rectY + inset), from: textView).y
            let label = "\(line + 1)" as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 6, y: y + 1.5), withAttributes: attrs)
            line += 1
        }
    }
}

// MARK: - Find

/// Edit > Find for the file editor. SwiftUI's default menus have no Find items, so ⌘F never reached
/// the text view's find bar: these send the standard text finder actions to it.
@MainActor
enum EditorFind {
    static func perform(_ action: NSTextFinder.Action) {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        let selector = #selector(NSResponder.performTextFinderAction(_:))
        // The focused editor first; otherwise the editor in the front window, so ⌘F works after a
        // click in the sidebar too.
        if let focused = NSApp.keyWindow?.firstResponder as? NSTextView, focused.usesFindBar {
            focused.performTextFinderAction(sender)
            return
        }
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let textView = editor(in: window.contentView) else {
            NSSound.beep()
            return
        }
        window.makeFirstResponder(textView)
        NSApp.sendAction(selector, to: textView, from: sender)
    }

    private static func editor(in view: NSView?) -> NSTextView? {
        guard let view, !view.isHiddenOrHasHiddenAncestor else { return nil }
        if let textView = view as? NSTextView, textView.usesFindBar { return textView }
        for sub in view.subviews { if let found = editor(in: sub) { return found } }
        return nil
    }
}

struct FindCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Menu("Find") {
                Button("Find…") { EditorFind.perform(.showFindInterface) }
                    .keyboardShortcut("f")
                Button("Find and Replace…") { EditorFind.perform(.showReplaceInterface) }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                Button("Find Next") { EditorFind.perform(.nextMatch) }
                    .keyboardShortcut("g")
                Button("Find Previous") { EditorFind.perform(.previousMatch) }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Use Selection for Find") { EditorFind.perform(.setSearchString) }
                    .keyboardShortcut("e")
            }
        }
    }
}
