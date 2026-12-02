import SwiftUI

struct BrowserEntry: Identifiable, Hashable {
    let rel: String
    let name: String
    let isDirectory: Bool
    let ignored: Bool
    var id: String { rel }
}

/// The whole tree of one worktree, read folder by folder as they are opened.
@Observable
@MainActor
final class FileBrowser {
    let root: String
    private(set) var children: [String: [BrowserEntry]] = [:]
    var expanded: Set<String> = []

    nonisolated private static let hidden: Set<String> = [".git", ".DS_Store"]

    init(root: String) {
        self.root = root
        Task { await load("") }
    }

    func load(_ dir: String) async {
        let root = root
        let entries = await Task.detached(priority: .userInitiated) { () -> [(String, Bool)] in
            let fm = FileManager.default
            let path = dir.isEmpty ? root : root + "/" + dir
            let names = (try? fm.contentsOfDirectory(atPath: path)) ?? []
            return names.filter { !Self.hidden.contains($0) }.map { name in
                var isDir: ObjCBool = false
                fm.fileExists(atPath: path + "/" + name, isDirectory: &isDir)
                return (name, isDir.boolValue)
            }
        }.value
        let rels = entries.map { dir.isEmpty ? $0.0 : dir + "/" + $0.0 }
        let ignored = await Git.ignored(rels, in: root)
        children[dir] = zip(entries, rels)
            .map { BrowserEntry(rel: $1, name: $0.0, isDirectory: $0.1, ignored: ignored.contains($1)) }
            .sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
    }

    func toggle(_ dir: String) {
        if expanded.contains(dir) {
            expanded.remove(dir)
        } else {
            expanded.insert(dir)
            Task { await load(dir) }
        }
    }

    /// Opens every folder above a file so it shows in the tree.
    func reveal(_ rel: String) async {
        var dir = ""
        let parts = rel.split(separator: "/").dropLast()
        for part in parts {
            dir = dir.isEmpty ? String(part) : dir + "/" + part
            expanded.insert(dir)
            if children[dir] == nil { await load(dir) }
        }
    }

    /// Re-reads the folders on screen (files created or deleted meanwhile).
    func reloadVisible() async {
        await load("")
        for dir in expanded { await load(dir) }
    }

    /// Visible rows, in order.
    func rows() -> [(entry: BrowserEntry, depth: Int)] {
        var result: [(BrowserEntry, Int)] = []
        func walk(_ dir: String, depth: Int) {
            for entry in children[dir] ?? [] {
                result.append((entry, depth))
                if entry.isDirectory && expanded.contains(entry.rel) { walk(entry.rel, depth: depth + 1) }
            }
        }
        walk("", depth: 0)
        return result
    }
}

// MARK: - Rows

struct BrowserLine: View {
    @Environment(Store.self) private var store
    let entry: BrowserEntry
    let depth: Int
    let status: Character?
    let containsChanges: Bool
    let browser: FileBrowser

    var body: some View {
        let id = "all:" + entry.rel
        let selected = store.selectedFileID == id
        let expanded = browser.expanded.contains(entry.rel)
        HStack(spacing: 6) {
            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 10)
                Image(systemName: expanded ? "folder.fill" : "folder")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.folder)
            } else {
                let icon = Theme.fileIcon(entry.name)
                Image(systemName: icon.symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(icon.color)
                    .frame(width: 16)
                    .padding(.leading, 16)
            }
            Text(entry.name)
                .font(.system(size: 12.5))
                .foregroundStyle(status.map { Theme.status($0) } ?? (containsChanges ? Theme.modified : Color.primary))
                .strikethrough(status == "D", color: Theme.deleted)
                .lineLimit(1)
                .truncationMode(.middle)
            if containsChanges && entry.isDirectory {
                Circle().fill(Theme.modified).frame(width: 5, height: 5)
            }
            Spacer(minLength: 4)
            if let status {
                Text(status == "?" ? "U" : String(status))
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.status(status))
                    .frame(width: 16, height: 16)
                    .background(Theme.status(status).opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
        }
        .opacity(entry.ignored ? 0.5 : 1)
        .padding(.leading, CGFloat(depth) * 14)
        .rowChrome(selected: selected)
        .onTapGesture { activate() }
        .selectableRow(entry.rel, selected: selected) { activate() }
        .help(entry.ignored ? entry.rel + " (ignored by git)" : entry.rel)
        .contextMenu {
            Button("Open in Default App") { store.openFile(browser.root + "/" + entry.rel) }
            Button("Reveal in Finder") { store.reveal(browser.root + "/" + entry.rel) }
            Button("Copy Path") { store.copy(entry.rel) }
        }
    }

    private func activate() {
        if entry.isDirectory {
            withAnimation(.easeOut(duration: 0.15)) { browser.toggle(entry.rel) }
        } else {
            store.selectedFileID = "all:" + entry.rel
        }
    }
}

// MARK: - Go to file (⌘P)

struct QuickOpenView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var files: [String] = []
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    var body: some View {
        let results = Self.search(query, in: files)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("", text: $query, prompt: Text("Go to file in \(store.selectedWorktree?.displayName ?? "")"))
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($focused)
                    .onSubmit { open(results) }
                    .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(results.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
                    .onChange(of: query) { highlighted = 0 }
                if files.isEmpty { ProgressView().controlSize(.small) }
            }
            .padding(14)
            Theme.hairline.frame(height: 0.5)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(results.enumerated()), id: \.element) { index, path in
                            let name = (path as NSString).lastPathComponent
                            let icon = Theme.fileIcon(name)
                            HStack(spacing: 8) {
                                Image(systemName: icon.symbol)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(icon.color)
                                    .frame(width: 16)
                                Text(name).font(.system(size: 13, weight: .medium))
                                Text((path as NSString).deletingLastPathComponent)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                Spacer(minLength: 0)
                            }
                            .rowChrome(selected: index == highlighted)
                            .onTapGesture { highlighted = index; open(results) }
                            .selectableRow(path, selected: index == highlighted) { highlighted = index; open(results) }
                            .id(path)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: highlighted) {
                    if results.indices.contains(highlighted) { proxy.scrollTo(results[highlighted]) }
                }
            }
        }
        .frame(width: 620, height: 420)
        .background(Theme.editorBackground)
        .task {
            focused = true
            if let wt = store.selectedWorktree { files = await Git.allFiles(in: wt.path) }
        }
        .background {
            Button("") { dismiss() }.keyboardShortcut(.cancelAction).hidden()
        }
    }

    private func open(_ results: [String]) {
        guard results.indices.contains(highlighted) else { return }
        let path = results[highlighted]
        dismiss()
        Task { await store.showInBrowser(path) }
    }

    /// Fuzzy match: the query's characters in order; tighter and file-name matches rank first.
    static func search(_ query: String, in files: [String]) -> [String] {
        let q = Array(query.lowercased().filter { !$0.isWhitespace })
        guard !q.isEmpty else { return Array(files.prefix(60)) }
        var scored: [(String, Int)] = []
        for path in files {
            let lower = Array(path.lowercased())
            let nameStart = (path.lastIndex(of: "/").map { path.distance(from: path.startIndex, to: $0) + 1 }) ?? 0
            var qi = 0
            var score = 0
            var last = -2
            for (i, c) in lower.enumerated() where qi < q.count && c == q[qi] {
                score += (i == last + 1) ? 6 : 1
                if i >= nameStart { score += 3 }
                last = i
                qi += 1
            }
            guard qi == q.count else { continue }
            score -= lower.count / 12
            scored.append((path, score))
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(60).map(\.0)
    }
}
