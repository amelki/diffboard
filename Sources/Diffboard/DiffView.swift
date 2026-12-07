import SwiftUI

struct DiffLine: Identifiable, Equatable {
    enum Kind { case add, del, hunk, meta, context }
    let id: Int
    let kind: Kind
    let text: String
    let old: Int?
    let new: Int?

    static func parse(_ diff: String) -> [DiffLine] {
        var lines: [DiffLine] = []
        var oldLine = 0
        var newLine = 0
        var inHunk = false
        for (i, sub) in diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let raw = String(sub).replacingOccurrences(of: "\t", with: "    ")
            if raw.hasPrefix("@@") {
                // @@ -a,b +c,d @@
                let parts = raw.split(separator: " ")
                if parts.count >= 3 {
                    oldLine = Int(parts[1].dropFirst().split(separator: ",").first ?? "") ?? 0
                    newLine = Int(parts[2].dropFirst().split(separator: ",").first ?? "") ?? 0
                }
                inHunk = true
                lines.append(DiffLine(id: i, kind: .hunk, text: raw, old: nil, new: nil))
            } else if !inHunk || raw.hasPrefix("diff --git") {
                inHunk = false
                lines.append(DiffLine(id: i, kind: .meta, text: raw, old: nil, new: nil))
            } else if raw.hasPrefix("+") {
                lines.append(DiffLine(id: i, kind: .add, text: raw, old: nil, new: newLine))
                newLine += 1
            } else if raw.hasPrefix("-") {
                lines.append(DiffLine(id: i, kind: .del, text: raw, old: oldLine, new: nil))
                oldLine += 1
            } else if raw.hasPrefix("\\") {
                lines.append(DiffLine(id: i, kind: .meta, text: raw, old: nil, new: nil))
            } else {
                lines.append(DiffLine(id: i, kind: .context, text: raw, old: oldLine, new: newLine))
                oldLine += 1
                newLine += 1
            }
        }
        while let last = lines.last, last.text.isEmpty { lines.removeLast() }
        // The header above already names the file: drop git's own header lines.
        if lines.contains(where: { $0.kind == .hunk }) {
            let noise = ["diff --git", "index ", "--- ", "+++ ", "new file mode", "deleted file mode", "similarity index", "old mode", "new mode"]
            lines.removeAll { $0.kind == .meta && noise.contains(where: $0.text.hasPrefix) }
        }
        return lines
    }

    var isCode: Bool { kind == .add || kind == .del || kind == .context }

    /// The line without git's +/-/space marker.
    var body: String { String(text.dropFirst()) }

    /// The tokens of each code line, keyed by line id, ranges relative to `body`. Each hunk is
    /// tokenized as one block per side (old: context and deleted lines, new: context and added
    /// lines), so a docstring or a `/* */` comment that spans lines stays colored as a whole.
    static func tokens(_ lines: [DiffLine], language: Language) -> [Int: [(NSRange, TokenKind)]] {
        var result: [Int: [(NSRange, TokenKind)]] = [:]
        var block: [DiffLine] = []
        func flush() {
            tokenize(block.filter { $0.kind != .add }, language, into: &result)
            // The new side goes last, so context lines keep its tokens.
            tokenize(block.filter { $0.kind != .del }, language, into: &result)
            block.removeAll()
        }
        for line in lines {
            if line.isCode { block.append(line) } else { flush() }
        }
        flush()
        return result
    }

    private static func tokenize(_ side: [DiffLine], _ language: Language, into result: inout [Int: [(NSRange, TokenKind)]]) {
        guard !side.isEmpty else { return }
        let bodies = side.map(\.body)
        let lengths = bodies.map { ($0 as NSString).length }
        var starts: [Int] = []
        var offset = 0
        for length in lengths {
            starts.append(offset)
            offset += length + 1
        }
        var found = Array(repeating: [(NSRange, TokenKind)](), count: side.count)
        let text = bodies.joined(separator: "\n") as NSString
        var first = 0
        language.tokens(in: text, range: NSRange(location: 0, length: text.length)) { range, kind in
            while first + 1 < starts.count, starts[first + 1] <= range.location { first += 1 }
            var i = first
            while i < starts.count, starts[i] < NSMaxRange(range) {
                let lo = max(range.location, starts[i])
                let hi = min(NSMaxRange(range), starts[i] + lengths[i])
                if hi > lo { found[i].append((NSRange(location: lo - starts[i], length: hi - lo), kind)) }
                i += 1
            }
        }
        for (line, tokens) in zip(side, found) { result[line.id] = tokens }
    }
}

struct DiffView: View {
    @Environment(Store.self) private var store
    @State private var raw = ""
    @State private var lines: [DiffLine] = []
    @State private var tokens: [Int: [(NSRange, TokenKind)]] = [:]
    @State private var loadedID = ""
    @State private var editorStatus = EditorStatus()

    var body: some View {
        if let wt = store.selectedWorktree, let state = store.states[wt.path],
           let resolved = store.resolveSelectedFile(in: wt, state: state) {
            let change = resolved.change
            let clean = resolved.clean
            let fullPath = wt.path + "/" + change.trimmedPath
            let canEdit = change.code != "D" && !change.isDirectory
            let showEditor = canEdit && (clean || store.detailMode == .file)
            VStack(spacing: 0) {
                header(change: change, worktree: wt, state: state, canEdit: canEdit, clean: clean)
                Theme.hairline.frame(height: 0.5)
                if showEditor {
                    FileEditorView(path: fullPath, root: wt.path, tick: store.tick)
                        .id(fullPath)
                        .onPreferenceChange(EditorStatusKey.self) { editorStatus = $0 }
                } else if loadedID != change.id {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if lines.isEmpty {
                    ContentUnavailableView("No textual difference", systemImage: "doc")
                } else {
                    let maxNumber = lines.compactMap { max($0.old ?? 0, $0.new ?? 0) }.max() ?? 0
                    let gutter = CGFloat(String(maxNumber).count) * 7.5 + 10
                    let showOld = lines.contains { $0.old != nil }
                    let showNew = lines.contains { $0.new != nil }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(lines) {
                                DiffLineRow(line: $0, oldWidth: showOld ? gutter : 0, newWidth: showNew ? gutter : 0, tokens: tokens[$0.id])
                            }
                        }
                        .padding(.bottom, 12)
                    }
                    .background(Theme.editorBackground)
                }
            }
            .task(id: "\(wt.path)|\(change.id)|\(store.tick)") {
                let text = await Git.diff(for: change, in: wt.path, base: state.compareBase)
                if text != raw || loadedID != change.id {
                    let parsed = DiffLine.parse(text)
                    var found: [Int: [(NSRange, TokenKind)]] = [:]
                    if let language = Language.forPath(change.path) {
                        found = await Task.detached(priority: .userInitiated) {
                            DiffLine.tokens(parsed, language: language)
                        }.value
                    }
                    guard !Task.isCancelled else { return }
                    raw = text
                    lines = parsed
                    tokens = found
                    loadedID = change.id
                }
            }
        } else {
            ContentUnavailableView("Select a file to see its diff", systemImage: "doc.text.magnifyingglass")
        }
    }

    private func header(change: FileChange, worktree: Worktree, state: WorktreeState, canEdit: Bool, clean: Bool) -> some View {
        @Bindable var store = store
        let full = worktree.path + "/" + change.trimmedPath
        let added = lines.filter { $0.kind == .add }.count
        let removed = lines.filter { $0.kind == .del }.count
        let icon = change.isDirectory ? (symbol: "folder", color: Theme.folder) : Theme.fileIcon(change.name)
        let folder = (change.trimmedPath as NSString).deletingLastPathComponent
        return HStack(spacing: 10) {
            Image(systemName: icon.symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(icon.color)
                .frame(width: 30, height: 30)
                .background(icon.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(change.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if clean {
                        Badge(text: "Unchanged", color: .secondary)
                    } else {
                        Badge(text: change.area == .committed ? "Committed" : Theme.statusName(change.code), color: change.statusColor)
                        if added > 0 { Badge(text: "+\(added)", color: Theme.added) }
                        if removed > 0 { Badge(text: "−\(removed)", color: Theme.deleted) }
                    }
                    if (clean || store.detailMode == .file) && canEdit && !editorStatus.label.isEmpty {
                        Badge(text: editorStatus.label, color: editorStatus.color)
                    }
                }
                Text(folder.isEmpty ? "/" : folder.replacingOccurrences(of: "/", with: "  ›  "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Picker("", selection: $store.detailMode) {
                Label("Diff", systemImage: "plusminus").tag(DetailMode.diff)
                Label("File", systemImage: "doc.plaintext").tag(DetailMode.file)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(!canEdit || clean)
            .opacity(clean ? 0 : 1)
            .help("Diff (⌘1) or the whole file, editable with autosave (⌘2)")
            .background {
                Button("") { store.detailMode = .diff }.keyboardShortcut("1").hidden()
                Button("") { store.detailMode = .file }.keyboardShortcut("2").hidden()
            }
            ControlGroup {
                Button { store.openFile(full) } label: { Image(systemName: "arrow.up.forward.app") }
                    .help("Open in the default app")
                    .disabled(change.code == "D")
                Button { store.reveal(full) } label: { Image(systemName: "folder") }
                    .help("Reveal in Finder")
                Button { store.copy(change.trimmedPath) } label: { Image(systemName: "doc.on.doc") }
                    .help("Copy path")
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private struct DiffLineRow: View {
    let line: DiffLine
    let oldWidth: CGFloat
    let newWidth: CGFloat
    let tokens: [(NSRange, TokenKind)]?

    private var isCode: Bool { line.isCode }

    /// The line without git's +/-/space marker, colored when the language is known.
    private var content: Text {
        let body = line.body
        if body.isEmpty { return Text(" ") }
        if let tokens { return Text(Language.attributed(body, tokens: tokens)) }
        return Text(body)
    }

    var body: some View {
        if line.kind == .hunk {
            hunk
        } else if !isCode {
            Text(line.text.isEmpty ? " " : line.text)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .top, spacing: 0) {
                HStack(spacing: 0) {
                    if oldWidth > 0 {
                        Text(line.old.map(String.init) ?? "")
                            .frame(width: oldWidth, alignment: .trailing)
                    }
                    if newWidth > 0 {
                        Text(line.new.map(String.init) ?? "")
                            .frame(width: newWidth, alignment: .trailing)
                    }
                }
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .padding(.trailing, 6)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 1)
                .background(gutter)
                Text(marker)
                    .foregroundStyle(markerColor)
                    .frame(width: 16)
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .font(.system(size: 12, design: .monospaced))
            .lineSpacing(2)
            .padding(.vertical, 0.5)
            .background(background)
        }
    }

    /// "@@ -10,6 +10,8 @@ def foo():" shown as a quiet separator with its context.
    private var hunk: some View {
        let parts = line.text.components(separatedBy: "@@")
        let context = parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespaces) : ""
        let range = line.text.split(separator: " ").dropFirst(2).first.map { String($0.dropFirst()) } ?? ""
        let start = range.split(separator: ",").first.map(String.init) ?? ""
        return HStack(spacing: 8) {
            Image(systemName: "ellipsis")
                .font(.system(size: 10, weight: .bold))
            Text("Line \(start)")
                .font(.system(size: 11, weight: .medium))
            if !context.isEmpty {
                Text(context)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
        }
        .foregroundStyle(Theme.hunkText)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Theme.hunkBackground)
        .overlay(alignment: .top) { Theme.hairline.frame(height: 0.5) }
        .overlay(alignment: .bottom) { Theme.hairline.frame(height: 0.5) }
    }

    private var marker: String {
        switch line.kind {
        case .add: "+"
        case .del: "−"
        default: " "
        }
    }

    private var markerColor: Color {
        switch line.kind {
        case .add: Theme.added
        case .del: Theme.deleted
        default: .clear
        }
    }

    private var gutter: Color {
        switch line.kind {
        case .add: Theme.addGutter
        case .del: Theme.delGutter
        default: Theme.gutterBackground
        }
    }

    private var background: Color {
        switch line.kind {
        case .add: Theme.addBackground
        case .del: Theme.delBackground
        default: .clear
        }
    }
}
