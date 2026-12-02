import SwiftUI

struct SidebarView: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                PillPicker(selection: $store.sidebarMode, options: [
                    (SidebarMode.worktrees, "Worktrees", "square.stack.3d.up.fill"),
                    (SidebarMode.sessions, "Sessions", "bubble.left.and.bubble.right.fill"),
                ])
                SearchField(text: $store.search, prompt: store.sidebarMode == .sessions ? "Search sessions" : "Search worktrees, branches, sessions")
                filters
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 8)
            Theme.hairline.frame(height: 0.5)
            if store.sidebarMode == .sessions {
                SessionsList()
            } else {
                WorktreesList()
            }
        }
        .overlay {
            if store.loading {
                ProgressView("Scanning repositories…").controlSize(.small)
            }
        }
    }

    @ViewBuilder private var filters: some View {
        @Bindable var store = store
        HStack(spacing: 5) {
            if store.sidebarMode == .sessions {
                ToggleChip(title: "With changes", symbol: "pencil.line", isOn: $store.sessionsWithChangesOnly,
                           help: "Only sessions with uncommitted files, or worktree commits not in origin/main yet")
                ToggleChip(title: "Active", symbol: "bolt.fill", isOn: $store.onlyActive,
                           help: "Hide done (✅), archived and idle for 14 days")
                MenuChip(selection: $store.sessionGrouping,
                         options: [(SessionGrouping.folder, "Folder"), (SessionGrouping.status, "Status")],
                         symbol: "rectangle.3.group", help: "Group sessions by")
                if store.sessionGrouping == .folder {
                    MenuChip(selection: $store.sessionOrder,
                             options: [(SessionOrder.recent, "Recent"), (SessionOrder.status, "Status")],
                             symbol: "arrow.up.arrow.down", help: "Inside each folder")
                }
            } else {
                ToggleChip(title: "Active", symbol: "bolt.fill", isOn: $store.onlyActive,
                           help: "Only worktrees with changes, commits ahead or live sessions")
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Keyboard-navigable list

/// A scrolling list of custom rows; ↑ ↓ move the selection, ⏎ runs `onReturn`.
struct NavigableList<ID: Hashable, Content: View>: View {
    let items: [ID]
    @Binding var selection: ID?
    var onReturn: (ID) -> Void = { _ in }
    var autofocus = false
    @ViewBuilder let content: Content
    @FocusState private var focused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    content
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .simultaneousGesture(TapGesture().onEnded { focused = true })
            .onAppear { if autofocus { DispatchQueue.main.async { focused = true } } }
            // A selection made elsewhere (Go to file) scrolls into view.
            .onChange(of: selection) {
                guard let selection, items.contains(selection) else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(selection) }
            }
            .onKeyPress(.downArrow) { move(1, proxy); return .handled }
            .onKeyPress(.upArrow) { move(-1, proxy); return .handled }
            .onKeyPress(.return) {
                if let selection { onReturn(selection) }
                return .handled
            }
        }
    }

    private func move(_ delta: Int, _ proxy: ScrollViewProxy) {
        guard !items.isEmpty else { return }
        let index = selection.flatMap { items.firstIndex(of: $0) }
        let next = index.map { min(max($0 + delta, 0), items.count - 1) } ?? 0
        selection = items[next]
        withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(items[next]) }
    }
}

// MARK: - Worktrees view

private struct WorktreesList: View {
    @Environment(Store.self) private var store

    private struct Block {
        let repo: Repo
        let worktrees: [(Worktree, [ClaudeSession], more: Int)]
    }

    var body: some View {
        @Bindable var store = store
        let blocks = makeBlocks()
        let items = blocks.flatMap { block -> [SidebarItem] in
            guard expanded(block.repo) else { return [] }
            return block.worktrees.flatMap { wt, sessions, _ in [SidebarItem.worktree(wt.path)] + sessions.map { .session($0.id) } }
        }
        NavigableList(items: items, selection: $store.selection, onReturn: openIfSession, autofocus: true) {
            ForEach(blocks, id: \.repo.path) { block in
                SectionHeaderRow(
                    title: block.repo.name,
                    subtitle: (block.repo.path as NSString).deletingLastPathComponent.tildePath,
                    symbol: "shippingbox.fill",
                    count: block.worktrees.count,
                    expanded: expanded(block.repo),
                    toggle: { toggle(block.repo) }
                )
                .contextMenu {
                    Button("Reveal in Finder") { store.reveal(block.repo.path) }
                    Button("Hide this repository") { store.hiddenRepos.insert(block.repo.path) }
                }
                .padding(.top, block.repo.path == blocks.first?.repo.path ? 0 : 6)
                if expanded(block.repo) {
                    ForEach(block.worktrees, id: \.0.path) { wt, sessions, more in
                        WorktreeLine(worktree: wt)
                            .id(SidebarItem.worktree(wt.path))
                        ForEach(sessions) { session in
                            SessionLine(session: session, indent: 22, showLocation: false)
                                .id(SidebarItem.session(session.id))
                        }
                        if more > 0 || store.expandedSessionLists.contains(wt.path) {
                            moreButton(wt, more: more)
                        }
                    }
                }
            }
        }
    }

    private func openIfSession(_ item: SidebarItem) {
        if case .session(let id) = item, let s = store.session(id) { store.open(s) }
    }

    private func expanded(_ repo: Repo) -> Bool { !store.collapsedSessionSections.contains("repo-" + repo.path) }

    private func toggle(_ repo: Repo) {
        withAnimation(.easeOut(duration: 0.15)) {
            let key = "repo-" + repo.path
            if store.collapsedSessionSections.contains(key) { store.collapsedSessionSections.remove(key) } else { store.collapsedSessionSections.insert(key) }
        }
    }

    private func moreButton(_ wt: Worktree, more: Int) -> some View {
        let expanded = store.expandedSessionLists.contains(wt.path)
        return Button {
            withAnimation(.easeOut(duration: 0.15)) {
                if expanded { store.expandedSessionLists.remove(wt.path) } else { store.expandedSessionLists.insert(wt.path) }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: expanded ? "chevron.up" : "ellipsis")
                    .font(.system(size: 9, weight: .bold))
                Text(expanded ? "Fewer sessions" : "\(more) more sessions")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(.tertiary)
            .padding(.leading, 38)
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
    }

    private func makeBlocks() -> [Block] {
        let linkedMap = store.sessionsByWorktree
        let query = store.search.trimmingCharacters(in: .whitespaces)
        return store.orderedRepos.compactMap { repo in
            let worktrees = repo.worktrees
                .filter { wt in
                    let linked = linkedMap[wt.path] ?? []
                    return (!store.onlyActive || store.isActive(wt, linked: linked)) && store.matchesSearch(wt, linked: linked)
                }
                .sorted { a, b in
                    if a.isMain != b.isMain { return a.isMain }
                    return store.rank(a.path) < store.rank(b.path)
                }
                .map { wt -> (Worktree, [ClaudeSession], more: Int) in
                    let groups = store.sessionGroups(for: wt, linked: linkedMap[wt.path] ?? [])
                    let expanded = store.expandedSessionLists.contains(wt.path) || !query.isEmpty
                    let sessions = (groups.shown + (expanded ? groups.more : []))
                        .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || wt.path.localizedCaseInsensitiveContains(query) }
                    return (wt, sessions, query.isEmpty ? groups.more.count : 0)
                }
            return worktrees.isEmpty ? nil : Block(repo: repo, worktrees: worktrees)
        }
    }
}

private struct WorktreeLine: View {
    @Environment(Store.self) private var store
    let worktree: Worktree

    var body: some View {
        let state = store.states[worktree.path]
        let item = SidebarItem.worktree(worktree.path)
        HStack(spacing: 7) {
            Image(systemName: worktree.isMain ? "house.fill" : "arrow.triangle.branch")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(worktree.isMain ? Theme.modified : Theme.folder)
                .frame(width: 16)
            Text(worktree.displayName)
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)
            if let branch = worktree.secondaryBranch {
                Text(branch)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if let state {
                if state.error != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).help(state.error ?? "")
                }
                if state.localCount > 0 {
                    Badge(text: "\(state.localCount)", color: Theme.modified).help("\(state.localCount) uncommitted changes")
                }
                if state.committedCount > 0 {
                    Badge(text: "\(state.committedCount)", color: Theme.ahead, symbol: "arrow.up")
                        .help(state.compareLabel + " · \(state.committedCount) commits")
                }
            }
        }
        .rowChrome(selected: store.selection == item)
        .onTapGesture { store.selection = item }
        .selectableRow(worktree.displayName, selected: store.selection == item) { store.selection = item }
        .help(worktree.path.tildePath + (worktree.branch.map { "\n" + $0 } ?? ""))
        .contextMenu {
            Button("Reveal in Finder") { store.reveal(worktree.path) }
            Button("Open in Terminal") { store.openInTerminal(worktree.path) }
            Divider()
            Button("Copy Path") { store.copy(worktree.path) }
            if let branch = worktree.branch {
                Button("Copy Branch Name") { store.copy(branch) }
            }
        }
    }
}

// MARK: - Sessions view

private struct SessionsList: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        let sections = store.sessionSections()
        let items = sections.flatMap { section -> [SidebarItem] in
            guard expanded(section) else { return [] }
            return section.groups.flatMap { $0.sessions.map { SidebarItem.session($0.id) } }
        }
        NavigableList(items: items, selection: $store.selection, onReturn: open, autofocus: true) {
            ForEach(sections) { section in
                let repoPath = section.id.hasPrefix("folder-") ? String(section.id.dropFirst(7)) : nil
                let main = repoPath.flatMap { store.worktree($0) }
                SectionHeaderRow(
                    title: section.title,
                    subtitle: section.subtitle,
                    symbol: store.sessionGrouping == .folder ? (main != nil ? "shippingbox.fill" : "folder.fill") : nil,
                    count: section.count,
                    expanded: expanded(section),
                    toggle: { toggle(section) },
                    onSelect: main.map { wt in { store.selection = .worktree(wt.path) } },
                    selected: main.map { store.selection == .worktree($0.path) } ?? false
                )
                .padding(.top, section.id == sections.first?.id ? 0 : 6)
                if expanded(section) {
                    ForEach(section.groups, id: \.status) { group in
                        if let status = group.status {
                            Text("\(status.title)  \(group.sessions.count)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.leading, 26)
                                .padding(.top, 5)
                                .padding(.bottom, 1)
                        }
                        ForEach(group.sessions) { session in
                            SessionLine(session: session, indent: 10)
                                .id(SidebarItem.session(session.id))
                        }
                    }
                }
            }
        }
        .overlay {
            if !store.loading && sections.isEmpty {
                ContentUnavailableView {
                    Label(store.sessionsWithChangesOnly ? "All clean" : "No session", systemImage: "checkmark.seal")
                } description: {
                    Text(store.sessionsWithChangesOnly ? "No session has pending changes." : "Nothing matches these filters.")
                }
            }
        }
    }

    private func open(_ item: SidebarItem) {
        if case .session(let id) = item, let s = store.session(id) { store.open(s) }
    }

    private func expanded(_ section: SessionSection) -> Bool { !store.collapsedSessionSections.contains(section.id) }

    private func toggle(_ section: SessionSection) {
        withAnimation(.easeOut(duration: 0.15)) {
            if store.collapsedSessionSections.contains(section.id) {
                store.collapsedSessionSections.remove(section.id)
            } else {
                store.collapsedSessionSections.insert(section.id)
            }
        }
    }
}

/// One line per session: status, title, then what is pending and whether it runs in main or a worktree.
struct SessionLine: View {
    @Environment(Store.self) private var store
    let session: ClaudeSession
    var indent: CGFloat = 0
    var showLocation = true
    @State private var hovering = false

    var body: some View {
        let worktree = store.worktree(for: session)
        let state = worktree.flatMap { store.states[$0.path] }
        let pending = store.pendingCount(for: session).local
        let item = SidebarItem.session(session.id)
        HStack(spacing: 7) {
            Text(session.statusEmoji ?? "💬")
                .font(.system(size: 12))
                .frame(width: 16)
            Text(session.titleWithoutEmoji)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if hovering {
                Button {
                    store.open(session)
                } label: {
                    Image(systemName: "arrow.up.forward.app.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("Open this session in Claude (⏎)")
                .transition(.opacity)
            }
            if pending > 0 { Badge(text: "\(pending)", color: Theme.modified).help("\(pending) uncommitted changes") }
            if let worktree, !worktree.isMain, let state, state.committedCount > 0 {
                Badge(text: "\(state.committedCount)", color: Theme.ahead, symbol: "arrow.up").help(state.compareLabel)
            }
            if showLocation {
                if let worktree {
                    Image(systemName: worktree.isMain ? "house.fill" : "arrow.triangle.branch")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 14)
                        .help(worktree.isMain ? "Main checkout" : "Worktree \(worktree.displayName)")
                } else {
                    Color.clear.frame(width: 14, height: 1)
                }
            }
        }
        .padding(.leading, indent)
        .rowChrome(selected: store.selection == item)
        .onTapGesture { store.selection = item }
        .selectableRow(session.title, selected: store.selection == item) { store.selection = item }
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hovering = h } }
        .help(session.title)
        .opacity(session.isArchived ? 0.55 : 1)
        .contextMenu {
            Button("Open in Claude") { store.open(session) }
            Button("Copy Session Link") { store.copy(session.deepLink.absoluteString) }
            if let worktree {
                Divider()
                Button("Reveal Worktree in Finder") { store.reveal(worktree.path) }
                Button("Open Worktree in Terminal") { store.openInTerminal(worktree.path) }
            }
        }
    }
}
