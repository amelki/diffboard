import SwiftUI

struct TreeNode: Identifiable {
    let id: String
    let name: String
    var children: [TreeNode]?
    var change: FileChange?
    var fileCount: Int
}

/// Builds the folder tree of a set of changes, merging single-child folders like IntelliJ ("a/b/c").
func buildTree(_ changes: [FileChange], area: ChangeArea) -> [TreeNode] {
    final class Dir {
        var dirs: [String: Dir] = [:]
        var files: [FileChange] = []
    }
    let root = Dir()
    for change in changes {
        let comps = change.trimmedPath.split(separator: "/").map(String.init)
        var dir = root
        for comp in comps.dropLast() {
            if let next = dir.dirs[comp] { dir = next } else {
                let next = Dir()
                dir.dirs[comp] = next
                dir = next
            }
        }
        dir.files.append(change)
    }
    func convert(_ dir: Dir, prefix: String) -> [TreeNode] {
        var nodes: [TreeNode] = []
        for name in dir.dirs.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            var sub = dir.dirs[name]!
            var label = name
            var path = prefix + name
            while sub.files.isEmpty, sub.dirs.count == 1, let (childName, child) = sub.dirs.first {
                label += "/" + childName
                path += "/" + childName
                sub = child
            }
            let children = convert(sub, prefix: path + "/")
            let count = children.reduce(0) { $0 + $1.fileCount }
            nodes.append(TreeNode(id: "\(area.rawValue):dir:\(path)", name: label, children: children, change: nil, fileCount: count))
        }
        for file in dir.files.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            nodes.append(TreeNode(id: file.id, name: file.name, children: nil, change: file, fileCount: 1))
        }
        return nodes
    }
    return convert(root, prefix: "")
}

struct ChangesView: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        if let wt = store.selectedWorktree {
            let state = store.states[wt.path] ?? WorktreeState()
            let session = store.selectedSession
            let sections = sections(state: state, worktree: wt, session: session)
            VStack(spacing: 0) {
                ChangesHeader(worktree: wt, state: state, session: session)
                PillPicker(selection: $store.changesMode, options: [
                    (ChangesMode.changes, "Changes", "plusminus"),
                    (ChangesMode.all, "All files", "folder"),
                ])
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
                Theme.hairline.frame(height: 0.5)
                if store.changesMode == .all {
                    AllFilesList(worktree: wt, state: state)
                } else {
                let rows = flatten(sections)
                let fileIDs = rows.compactMap { row -> String? in
                    if case .file(let change, _) = row.kind { return change.id }
                    return nil
                }
                NavigableList(items: fileIDs, selection: $store.selectedFileID, onReturn: { _ in
                    store.detailMode = store.detailMode == .diff ? .file : .diff
                }) {
                    ForEach(rows) { row in
                        switch row.kind {
                        case .section(let section):
                            SectionHeaderRow(
                                title: section.title,
                                symbol: section.area.symbol,
                                tint: section.area.tint,
                                count: section.changes.count,
                                expanded: !store.collapsedNodes.contains(row.id),
                                toggle: { toggleNode(row.id) }
                            )
                            .padding(.top, row.id == rows.first?.id ? 0 : 8)
                        case .folder(let node, let depth):
                            FolderLine(node: node, depth: depth, expanded: !store.collapsedNodes.contains(node.id)) {
                                toggleNode(node.id)
                            }
                        case .file(let change, let depth):
                            FileRow(change: change, worktree: wt, depth: depth)
                                .id(change.id)
                        }
                    }
                }
                .overlay {
                    if sections.isEmpty {
                        if let error = state.error {
                            ContentUnavailableView("git failed", systemImage: "exclamationmark.triangle", description: Text(error))
                        } else if session != nil && store.onlySessionFiles && wt.isMain {
                            ContentUnavailableView("No pending change from this session", systemImage: "checkmark.circle",
                                                   description: Text("Its edits are committed, reverted, or were made outside Edit/Write."))
                        } else {
                            ContentUnavailableView("Nothing to commit", systemImage: "checkmark.circle")
                        }
                    }
                }
                }
            }
            .navigationTitle(session?.titleWithoutEmoji ?? wt.displayName)
        } else if let session = store.selectedSession {
            ContentUnavailableView {
                Label(session.titleWithoutEmoji, systemImage: "folder.badge.questionmark")
            } description: {
                Text("This session runs in \(session.cwd.tildePath), which is not a git checkout Diffboard knows (or no longer exists).")
            } actions: {
                Button("Open in Claude") { store.open(session) }
            }
        } else {
            ContentUnavailableView("Select a worktree or a session", systemImage: "arrow.triangle.branch")
        }
    }

    private func toggleNode(_ id: String) {
        withAnimation(.easeOut(duration: 0.15)) {
            if store.collapsedNodes.contains(id) { store.collapsedNodes.remove(id) } else { store.collapsedNodes.insert(id) }
        }
    }

    /// The visible rows of the tree, in order: section headers, open folders and their files.
    private func flatten(_ sections: [SectionData]) -> [TreeRow] {
        var rows: [TreeRow] = []
        func walk(_ nodes: [TreeNode], depth: Int) {
            for node in nodes {
                if let children = node.children {
                    rows.append(TreeRow(id: node.id, kind: .folder(node, depth)))
                    if !store.collapsedNodes.contains(node.id) { walk(children, depth: depth + 1) }
                } else if let change = node.change {
                    rows.append(TreeRow(id: change.id, kind: .file(change, depth)))
                }
            }
        }
        for section in sections {
            let id = "section:" + section.area.rawValue
            rows.append(TreeRow(id: id, kind: .section(section)))
            if !store.collapsedNodes.contains(id) { walk(buildTree(section.changes, area: section.area), depth: 0) }
        }
        return rows
    }

    struct TreeRow: Identifiable {
        enum Kind {
            case section(SectionData)
            case folder(TreeNode, Int)
            case file(FileChange, Int)
        }
        let id: String
        let kind: Kind
    }

    struct SectionData {
        let area: ChangeArea
        let title: String
        let changes: [FileChange]
    }

    private func sections(state: WorktreeState, worktree: Worktree, session: ClaudeSession?) -> [SectionData] {
        // A worktree belongs to its session: show all of it. In a shared main checkout, filter.
        let keep: (FileChange) -> Bool = { change in
            guard let session, store.onlySessionFiles, worktree.isMain else { return true }
            return store.sessionIds(touching: change, in: worktree).contains(session.id)
        }
        var result: [SectionData] = []
        for area in ChangeArea.allCases {
            let changes = (area == .committed ? state.committed : state.changes.filter { $0.area == area }).filter(keep)
            guard !changes.isEmpty else { continue }
            let title = area == .committed
                ? "\(state.compareLabel) · \(state.committedCount) commit\(state.committedCount > 1 ? "s" : "")"
                : area.title
            result.append(SectionData(area: area, title: title, changes: changes))
        }
        return result
    }
}

private struct ChangesHeader: View {
    @Environment(Store.self) private var store
    let worktree: Worktree
    let state: WorktreeState
    let session: ClaudeSession?

    var body: some View {
        @Bindable var store = store
        Card {
        VStack(alignment: .leading, spacing: 8) {
            if let session {
                HStack(alignment: .top) {
                    Text(session.statusEmoji ?? "💬").font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.titleWithoutEmoji).font(.headline).lineLimit(3)
                        Text("Last activity " + Format.ago(session.lastActivity)
                             + (session.isArchived ? " · archived" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open in Claude") { store.open(session) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                if worktree.isMain {
                    Toggle("Only files this session edited (shared checkout)", isOn: $store.onlySessionFiles)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }
            }
            HStack(spacing: 6) {
                Image(systemName: worktree.isMain ? "house.fill" : "arrow.triangle.branch")
                    .foregroundStyle(Theme.folder)
                Text(state.branch ?? worktree.branch ?? "detached")
                    .font(.system(.callout, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let upstream = state.upstream {
                    Text("→ \(upstream)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if state.aheadUpstream > 0 { Badge(text: "\(state.aheadUpstream)", color: Theme.ahead, symbol: "arrow.up") }
                if state.behindUpstream > 0 { Badge(text: "\(state.behindUpstream)", color: Theme.warning, symbol: "arrow.down") }
                Spacer()
                Menu {
                    Button("Reveal in Finder") { store.reveal(worktree.path) }
                    Button("Open in Terminal") { store.openInTerminal(worktree.path) }
                    Button("Copy Path") { store.copy(worktree.path) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            Text(worktree.path.tildePath)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        }
        .padding(10)
    }
}

private struct FolderLine: View {
    let node: TreeNode
    let depth: Int
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .frame(width: 10)
            Image(systemName: expanded ? "folder.fill" : "folder")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.folder)
            Text(node.name)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(node.fileCount)")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(.leading, CGFloat(depth) * 14)
        .rowChrome(selected: false)
        .onTapGesture(perform: toggle)
        .selectableRow(node.name, selected: false, action: toggle)
    }
}

private struct FileRow: View {
    @Environment(Store.self) private var store
    let change: FileChange
    let worktree: Worktree
    var depth = 0

    var body: some View {
        let sessions = store.sessionIds(touching: change, in: worktree)
            .compactMap { store.session($0) }
            .sorted { $0.lastActivity > $1.lastActivity }
        let icon = change.isDirectory ? (symbol: "folder", color: Theme.folder) : Theme.fileIcon(change.name)
        HStack(spacing: 6) {
            Image(systemName: icon.symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(icon.color)
                .frame(width: 16)
                .padding(.leading, 16)
            Text(change.name)
                .font(.system(size: 12.5))
                .foregroundStyle(change.statusColor)
                .strikethrough(change.code == "D", color: Theme.deleted)
                .lineLimit(1)
                .truncationMode(.middle)
            if let orig = change.origPath {
                Text("← " + orig).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 4)
            ForEach(sessions.prefix(3)) { s in
                Text(s.statusEmoji ?? "💬")
                    .font(.caption)
                    .help("Edited by: " + s.title)
            }
            Text(change.code == "?" ? "U" : String(change.code))
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .foregroundStyle(change.statusColor)
                .frame(width: 16, height: 16)
                .background(change.statusColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .help(Theme.statusName(change.code))
        }
        .padding(.leading, CGFloat(depth) * 14)
        .rowChrome(selected: store.selectedFileID == change.id)
        .onTapGesture { store.selectedFileID = change.id }
        .selectableRow(change.trimmedPath, selected: store.selectedFileID == change.id) { store.selectedFileID = change.id }
        .contextMenu {
            Button("Open File") { store.openFile(worktree.path + "/" + change.trimmedPath) }
            Button("Reveal in Finder") { store.reveal(worktree.path + "/" + change.trimmedPath) }
            Button("Copy Path") { store.copy(change.trimmedPath) }
            if !sessions.isEmpty {
                Divider()
                ForEach(sessions) { s in
                    Button("Open Session: \(s.titleWithoutEmoji)") { store.open(s) }
                }
            }
        }
    }
}

extension FileChange {
    var statusColor: Color { Theme.status(code) }
}

extension ChangeArea {
    var symbol: String {
        switch self {
        case .conflicted: "exclamationmark.triangle.fill"
        case .staged: "checkmark.circle.fill"
        case .unstaged: "pencil.circle.fill"
        case .untracked: "plus.circle.fill"
        case .committed: "arrow.up.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .conflicted: Theme.conflict
        case .staged: Theme.added
        case .unstaged: Theme.modified
        case .untracked: Theme.untracked
        case .committed: Theme.ahead
        }
    }
}

/// Every file of the worktree, ignored ones dimmed, changed ones in their status color.
private struct AllFilesList: View {
    @Environment(Store.self) private var store
    let worktree: Worktree
    let state: WorktreeState

    var body: some View {
        @Bindable var store = store
        let browser = store.browser(for: worktree)
        let rows = browser.rows()
        let statuses = Dictionary(state.changes.map { ($0.trimmedPath, $0.code) }, uniquingKeysWith: { first, _ in first })
        let untrackedDirs = state.changes.filter { $0.area == .untracked && $0.isDirectory }.map(\.path)
        let changedDirs = Self.ancestors(of: state.changes)
        let ids = rows.filter { !$0.entry.isDirectory }.map { "all:" + $0.entry.rel }
        NavigableList(items: ids, selection: $store.selectedFileID, onReturn: { id in
            if let row = rows.first(where: { "all:" + $0.entry.rel == id }), row.entry.isDirectory { browser.toggle(row.entry.rel) }
        }) {
            ForEach(rows, id: \.entry.rel) { row in
                let rel = row.entry.rel
                BrowserLine(
                    entry: row.entry,
                    depth: row.depth,
                    status: statuses[rel] ?? (untrackedDirs.contains { rel.hasPrefix($0) } ? "?" : nil),
                    containsChanges: changedDirs.contains(rel),
                    browser: browser
                )
                .id("all:" + rel)
            }
        }
        .overlay {
            if rows.isEmpty { ProgressView().controlSize(.small) }
        }
        .task(id: store.tick / 7) { await browser.reloadVisible() }
    }

    static func ancestors(of changes: [FileChange]) -> Set<String> {
        var dirs = Set<String>()
        for change in changes {
            var path = ""
            for part in change.trimmedPath.split(separator: "/").dropLast() {
                path = path.isEmpty ? String(part) : path + "/" + part
                dirs.insert(path)
            }
            if change.isDirectory { dirs.insert(change.trimmedPath) }
        }
        return dirs
    }
}
