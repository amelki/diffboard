import AppKit
import Foundation
import Observation

@Observable
@MainActor
final class Store {
    var repos: [Repo] = []
    var states: [String: WorktreeState] = [:]
    var sessions: [ClaudeSession] = []
    /// session id -> absolute paths it edited
    var editsBySession: [String: Set<String>] = [:]
    /// absolute path -> session ids that edited it
    var sessionsByFile: [String: [String]] = [:]
    /// session id -> the linked worktree it works in, for a session started in a main checkout
    /// that edits files in one of the repo's worktrees (cd into it, no worktree of the app's own).
    private var editedWorktree: [String: String] = [:]

    var selection: SidebarItem? {
        didSet { if oldValue != selection { selectedFileID = nil } }
    }
    var selectedFileID: String?
    var search = ""
    var onlyActive: Bool = UserDefaults.standard.object(forKey: "onlyActive") as? Bool ?? true {
        didSet { UserDefaults.standard.set(onlyActive, forKey: "onlyActive") }
    }
    var onlySessionFiles = true
    var changesMode: ChangesMode = ChangesMode(rawValue: UserDefaults.standard.string(forKey: "changesMode") ?? "") ?? .changes {
        didSet { UserDefaults.standard.set(changesMode.rawValue, forKey: "changesMode") }
    }
    var quickOpenShown = false
    /// Set by a diffboard:// link: the editor of that file moves the caret there and takes the focus.
    var lineJump: LineJump?
    private var browsers: [String: FileBrowser] = [:]

    func browser(for worktree: Worktree) -> FileBrowser {
        if let existing = browsers[worktree.path] { return existing }
        let created = FileBrowser(root: worktree.path)
        browsers[worktree.path] = created
        return created
    }

    /// Go to file: switch to All files, open the folders above it, select it.
    func showInBrowser(_ rel: String) async {
        guard let wt = selectedWorktree else { return }
        changesMode = .all
        await browser(for: wt).reveal(rel)
        selectedFileID = "all:" + rel
    }

    /// The file selected in the middle column: one of the changes, or any file of the tree
    /// ("all:<path>"); `clean` when it has no change to diff.
    func resolveSelectedFile(in wt: Worktree, state: WorktreeState) -> (change: FileChange, clean: Bool)? {
        guard let id = selectedFileID else { return nil }
        if let change = allChanges(state).first(where: { $0.id == id }) { return (change, false) }
        guard id.hasPrefix("all:") else { return nil }
        let rel = String(id.dropFirst(4))
        if let change = state.changes.first(where: { $0.path == rel && $0.area == .unstaged })
            ?? state.changes.first(where: { $0.path == rel }) {
            return (change, false)
        }
        if state.changes.contains(where: { $0.area == .untracked && $0.isDirectory && rel.hasPrefix($0.path) }) {
            return (FileChange(area: .untracked, code: "?", path: rel, origPath: nil), false)
        }
        return (FileChange(area: .unstaged, code: " ", path: rel, origPath: nil), true)
    }
    var sidebarMode: SidebarMode = SidebarMode(rawValue: UserDefaults.standard.string(forKey: "sidebarMode") ?? "") ?? .worktrees {
        didSet { UserDefaults.standard.set(sidebarMode.rawValue, forKey: "sidebarMode") }
    }
    var detailMode: DetailMode = DetailMode(rawValue: UserDefaults.standard.string(forKey: "detailMode") ?? "") ?? .diff {
        didSet { UserDefaults.standard.set(detailMode.rawValue, forKey: "detailMode") }
    }
    var expandedSessionLists: Set<String> = []
    var collapsedNodes: Set<String> = []
    var hiddenRepos: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "hiddenRepos") ?? []) {
        didSet { UserDefaults.standard.set(Array(hiddenRepos), forKey: "hiddenRepos") }
    }
    var scanRoots: [String] = Store.initialScanRoots() {
        didSet { UserDefaults.standard.set(scanRoots, forKey: "scanRoots") }
    }

    /// DIFFBOARD_SCAN_ROOTS (colon-separated) wins, then what Settings saved, then the usual
    /// code folders that exist (~/Code, ~/Developer, ~/Projects, ~/src…).
    static func initialScanRoots() -> [String] {
        if let env = ProcessInfo.processInfo.environment["DIFFBOARD_SCAN_ROOTS"] {
            return env.split(separator: ":").map { (String($0) as NSString).expandingTildeInPath }
        }
        if let saved = UserDefaults.standard.stringArray(forKey: "scanRoots") { return saved }
        let home = NSHomeDirectory()
        let candidates = ["Code", "Developer", "Projects", "projects", "src", "dev", "GitHub", "repos", "workspace"].map { home + "/" + $0 }
        let existing = candidates.filter { FileManager.default.fileExists(atPath: $0) }
        return existing.isEmpty ? [home] : existing
    }
    /// Bumps on every refresh of the selected worktree, so the diff reloads.
    var tick = 0
    var loading = true
    var lastRefresh: Date?

    private let sessionLoader = SessionLoader()
    private let editIndex = EditIndex()
    private var started = false
    private var refreshingAll = false

    // MARK: Lifecycle

    func start() async {
        guard !started else { return }
        started = true
        await reloadSessions()
        await discoverRepos()
        loading = false
        Task { await updateEdits() }
        await refreshAll()

        // Selected worktree every 3 s, worktrees that moved lately every 20 s, everything every 5 min.
        loop(every: 3) { await $0.refreshSelected() }
        loop(every: 20) { await $0.refreshHot() }
        loop(every: 8) { await $0.reloadSessions() }
        loop(every: 30) { await $0.updateEdits() }
        loop(every: 300) { await $0.discoverRepos(); await $0.refreshAll() }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshHot() }
        }
    }

    private func loop(every seconds: Double, _ body: @escaping @MainActor (Store) async -> Void) {
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(seconds))
                guard let self else { return }
                await body(self)
            }
        }
    }

    // MARK: Discovery

    func discoverRepos() async {
        let roots = scanRoots
        let sessionCwds = sessions.map(\.cwd)
        let paths = await Task.detached(priority: .utility) { () -> [String] in
            var found = Set<String>()
            let fm = FileManager.default
            func walk(_ dir: String, depth: Int) {
                if fm.fileExists(atPath: dir + "/.git/HEAD") { found.insert(dir); return }
                guard depth > 0, let children = try? fm.contentsOfDirectory(atPath: dir) else { return }
                for child in children where !child.hasPrefix(".") && child != "node_modules" {
                    var isDir: ObjCBool = false
                    let path = dir + "/" + child
                    if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { walk(path, depth: depth - 1) }
                }
            }
            for root in roots { walk((root as NSString).expandingTildeInPath, depth: 3) }
            // Repos that sessions run in, even outside the scan roots.
            for cwd in sessionCwds where fm.fileExists(atPath: cwd + "/.git/HEAD") { found.insert(cwd) }
            return found.sorted()
        }.value

        let repos = await concurrentMap(paths, limit: 8) { path -> Repo in
            async let worktrees = Git.worktrees(repo: path)
            async let base = Git.baseRef(repo: path)
            return Repo(path: path, worktrees: await worktrees, baseRef: await base)
        }
        self.repos = repos.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        updateEditedWorktrees()
    }

    // MARK: Refresh

    func refreshAll() async {
        guard !refreshingAll else { return }
        refreshingAll = true
        defer { refreshingAll = false }
        // Pick up added / removed worktrees.
        let current = repos
        let updated = await concurrentMap(current, limit: 8) { repo -> Repo in
            var r = repo
            r.worktrees = await Git.worktrees(repo: repo.path)
            return r
        }
        repos = updated
        let alive = Set(updated.flatMap { $0.worktrees.map(\.path) })
        states = states.filter { alive.contains($0.key) }
        await refresh(updated.filter { !hiddenRepos.contains($0.path) }.flatMap(\.worktrees))
        lastRefresh = Date()
        recomputeOrder()
    }

    // MARK: Order

    /// Sidebar order, most recently active first. Recomputed only on a full refresh (launch, ⌘R,
    /// every 5 min) so rows don't jump under the mouse while sessions work.
    private var order: [String: Int] = [:]

    func activity(_ wt: Worktree, linked: [ClaudeSession]) -> Date {
        let session = linked.map(\.lastActivity).max() ?? .distantPast
        let touched = states[wt.path].flatMap { $0.isEmpty ? nil : $0.lastTouched } ?? .distantPast
        return max(session, touched)
    }

    func recomputeOrder() {
        let linked = sessionsByWorktree
        var keys: [(String, Date)] = []
        for repo in repos {
            let dates = repo.worktrees.map { ($0.path, activity($0, linked: linked[$0.path] ?? [])) }
            keys.append(contentsOf: dates)
            keys.append((repo.path + "#repo", dates.map(\.1).max() ?? .distantPast))
        }
        let sorted = keys.sorted { $0.1 > $1.1 }
        order = Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($1.0, $0) })
    }

    /// Position in the sidebar; anything new since the last full refresh goes first.
    func rank(_ key: String) -> Int { order[key] ?? -1 }

    var orderedRepos: [Repo] {
        repos.filter { !hiddenRepos.contains($0.path) }.sorted { rank($0.path + "#repo") < rank($1.path + "#repo") }
    }

    /// Active worktrees only; stale ones (old clones with forgotten changes) wait for the 5-minute pass.
    func refreshHot() async {
        guard !refreshingAll else { return }
        let linked = sessionsByWorktree
        let hot = repos.filter { !hiddenRepos.contains($0.path) }.flatMap(\.worktrees).filter { wt in
            isActive(wt, linked: linked[wt.path] ?? [])
        }
        await refresh(hot)
        lastRefresh = Date()
    }

    /// Recomputes these worktrees, a few at a time, publishing each result as it lands.
    private func refresh(_ worktrees: [Worktree]) async {
        let repoByPath = Dictionary(repos.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let jobs = worktrees.compactMap { wt in repoByPath[wt.repoPath].map { (wt, $0) } }
        await withTaskGroup(of: (String, WorktreeState).self) { group in
            var next = 0
            func add() {
                guard next < jobs.count else { return }
                let (wt, repo) = jobs[next]
                next += 1
                group.addTask(priority: .utility) { (wt.path, await Self.computeState(worktree: wt, repo: repo)) }
            }
            for _ in 0..<min(6, jobs.count) { add() }
            while let (path, state) = await group.next() {
                states[path] = state
                add()
            }
        }
    }

    func refreshSelected() async {
        guard let wt = selectedWorktree, let repo = repos.first(where: { $0.path == wt.repoPath }) else { return }
        let state = await Self.computeState(worktree: wt, repo: repo)
        states[wt.path] = state
        tick += 1
    }

    nonisolated static func computeState(worktree: Worktree, repo: Repo) async -> WorktreeState {
        var state = WorktreeState()
        do {
            try await Git.status(of: worktree.path, into: &state)
        } catch {
            state.error = error.localizedDescription
            return state
        }
        // Main checkout with an upstream: show what is not pushed. A worktree's branch: what it adds to origin/main.
        if worktree.isMain || state.branch == repo.defaultBranch, let upstream = state.upstream {
            state.compareBase = upstream
            state.compareLabel = "Not pushed to \(upstream)"
        } else if let base = repo.baseRef, state.branch != repo.baseRef {
            state.compareBase = base
            state.compareLabel = "Committed, not in \(base)"
        }
        if let base = state.compareBase {
            let (count, files) = await Git.committed(in: worktree.path, base: base)
            state.committedCount = count
            state.committed = files
        }
        var touched = Git.latestModification(of: state.changes.filter { $0.code != "D" }, in: worktree.path)
        if state.committedCount > 0, let commitDate = await Git.headCommitDate(in: worktree.path) {
            touched = max(touched ?? .distantPast, commitDate)
        }
        state.lastTouched = touched
        return state
    }

    func reloadSessions() async {
        let loaded = await sessionLoader.load()
        if loaded != sessions { sessions = loaded.sorted { $0.lastActivity > $1.lastActivity } }
    }

    func updateEdits() async {
        let cutoff = Date().addingTimeInterval(-14 * 86400)
        let candidates = sessions.filter { (!$0.isArchived || $0.lastActivity > cutoff) && $0.cliSessionId != nil }
        let ids = candidates.compactMap(\.cliSessionId)
        let byCli = await editIndex.update(cliSessionIds: ids)
        var bySession: [String: Set<String>] = [:]
        var byFile: [String: [String]] = [:]
        for s in candidates {
            guard let cli = s.cliSessionId, let files = byCli[cli], !files.isEmpty else { continue }
            bySession[s.id] = files
            for f in files { byFile[f, default: []].append(s.id) }
        }
        if bySession != editsBySession {
            editsBySession = bySession
            sessionsByFile = byFile
        }
        updateEditedWorktrees()
    }

    /// A session whose folder is a main checkout belongs to the linked worktree of that repo
    /// where it edited the most files, when it edited more there than in the main checkout.
    private func updateEditedWorktrees() {
        var map: [String: String] = [:]
        for s in sessions where s.worktreePath == nil {
            guard let files = editsBySession[s.id], !files.isEmpty,
                  let main = anchoredWorktree(s.cwd), main.isMain,
                  let repo = repos.first(where: { $0.path == main.repoPath }) else { continue }
            let linked = repo.worktrees.filter { !$0.isMain }
            guard !linked.isEmpty else { continue }
            var counts: [String: Int] = [:]
            var inMain = 0
            for f in files {
                if let wt = linked.filter({ f.hasPrefix($0.path + "/") }).max(by: { $0.path.count < $1.path.count }) {
                    counts[wt.path, default: 0] += 1
                } else if f.hasPrefix(main.path + "/") {
                    inMain += 1
                }
            }
            if let best = counts.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }),
               best.value > inMain {
                map[s.id] = best.key
            }
        }
        if map != editedWorktree { editedWorktree = map }
    }

    // MARK: Lookups

    var allWorktrees: [Worktree] { repos.flatMap(\.worktrees) }

    func worktree(_ path: String) -> Worktree? { allWorktrees.first { $0.path == path } }
    func session(_ id: String) -> ClaudeSession? { sessions.first { $0.id == id } }

    var selectedSession: ClaudeSession? {
        if case .session(let id) = selection { return session(id) }
        return nil
    }

    var selectedWorktree: Worktree? {
        switch selection {
        case .worktree(let path): return worktree(path)
        case .session(let id):
            guard let s = session(id) else { return nil }
            return worktree(for: s)
        case nil: return nil
        }
    }

    /// The worktree a session runs in: the deepest worktree containing its folder.
    func worktree(for session: ClaudeSession) -> Worktree? {
        if let path = editedWorktree[session.id], let wt = worktree(path) { return wt }
        return anchoredWorktree(session.anchorPath)
    }

    private func anchoredWorktree(_ anchor: String) -> Worktree? {
        allWorktrees
            .filter { anchor == $0.path || anchor.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
    }

    var sessionsByWorktree: [String: [ClaudeSession]] {
        var map: [String: [ClaudeSession]] = [:]
        for s in sessions {
            if let wt = worktree(for: s) { map[wt.path, default: []].append(s) }
        }
        return map
    }

    /// Sessions that edited this changed file (or something inside it, for an untracked folder).
    func sessionIds(touching change: FileChange, in worktree: Worktree) -> [String] {
        let abs = worktree.path + "/" + change.trimmedPath
        if change.isDirectory {
            let prefix = abs + "/"
            return editsBySession.filter { $0.value.contains { $0.hasPrefix(prefix) } }.map(\.key)
        }
        return sessionsByFile[abs] ?? []
    }

    func allChanges(_ state: WorktreeState) -> [FileChange] { state.changes + state.committed }

    /// Sessions to list under a worktree: those that touched one of its changes, then its live sessions.
    func sessionGroups(for wt: Worktree, linked: [ClaudeSession]) -> (shown: [ClaudeSession], more: [ClaudeSession]) {
        let state = states[wt.path] ?? WorktreeState()
        var touching = Set<String>()
        for change in allChanges(state) { touching.formUnion(sessionIds(touching: change, in: wt)) }
        // Live sessions and those that left changes here, most recent first; the rest behind "more".
        let pool = touching.compactMap { session($0) } + linked.filter { !$0.isArchived && !touching.contains($0.id) }
        let sorted = pool.sorted { $0.lastActivity > $1.lastActivity }
        let limit = wt.isMain ? 5 : 6
        return (Array(sorted.prefix(limit)), Array(sorted.dropFirst(limit)))
    }

    func changeCount(for session: ClaudeSession) -> Int {
        guard let wt = worktree(for: session), let state = states[wt.path] else { return 0 }
        return allChanges(state).filter { sessionIds(touching: $0, in: wt).contains(session.id) }.count
    }

    static let activeWindow: TimeInterval = 14 * 86400

    /// Something moved there lately: a changed file or a commit ahead touched within 14 days,
    /// or a live session active within 14 days.
    func isActive(_ wt: Worktree, linked: [ClaudeSession]) -> Bool {
        let cutoff = Date().addingTimeInterval(-Self.activeWindow)
        if let state = states[wt.path] {
            if state.error != nil { return true }
            if !state.isEmpty, let touched = state.lastTouched, touched > cutoff { return true }
        }
        // A session titled ✅ is done, even when not archived.
        return linked.contains { !$0.isArchived && $0.statusEmoji != "✅" && $0.lastActivity > cutoff }
    }

    var collapsedSessionSections: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "collapsedSessionSections") ?? []) {
        didSet { UserDefaults.standard.set(Array(collapsedSessionSections), forKey: "collapsedSessionSections") }
    }

    var sessionGrouping: SessionGrouping = SessionGrouping(rawValue: UserDefaults.standard.string(forKey: "sessionGrouping") ?? "") ?? .folder {
        didSet { UserDefaults.standard.set(sessionGrouping.rawValue, forKey: "sessionGrouping") }
    }

    var sessionsWithChangesOnly: Bool = UserDefaults.standard.object(forKey: "sessionsWithChangesOnly") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sessionsWithChangesOnly, forKey: "sessionsWithChangesOnly") }
    }

    /// Uncommitted files (its own in a shared main checkout, the whole worktree otherwise),
    /// or, in a worktree, commits not in origin/main yet.
    func pendingCount(for session: ClaudeSession) -> (local: Int, committed: Int) {
        guard let wt = worktree(for: session) else { return (0, 0) }
        let state = states[wt.path]
        if wt.isMain { return (changeCount(for: session), 0) }
        return (state?.localCount ?? 0, state?.committedCount ?? 0)
    }

    var sessionOrder: SessionOrder = SessionOrder(rawValue: UserDefaults.standard.string(forKey: "sessionOrder") ?? "") ?? .recent {
        didSet { UserDefaults.standard.set(sessionOrder.rawValue, forKey: "sessionOrder") }
    }

    func sessionSections() -> [SessionSection] {
        let byStatus = sessionsByStatus()
        switch sessionGrouping {
        case .status:
            return byStatus.map {
                SessionSection(id: "status-\($0.0.rawValue)", title: $0.0.title, subtitle: nil, groups: [(nil, $0.1)])
            }
        case .folder:
            // A git checkout groups under its repo (main and all its worktrees); anything else under its folder.
            let shown = byStatus.flatMap(\.1)
            let grouped = Dictionary(grouping: shown) { s in worktree(for: s)?.repoPath ?? s.cwd }
            return grouped
                .map { key, list in
                    let isRepo = repos.contains { $0.path == key }
                    let name = key == NSHomeDirectory() ? "~" : (key as NSString).lastPathComponent
                    let recent = list.sorted { $0.lastActivity > $1.lastActivity }
                    let groups: [(status: SessionStatus?, sessions: [ClaudeSession])]
                    switch sessionOrder {
                    case .recent:
                        groups = [(nil, recent)]
                    case .status:
                        let byStatusInFolder = Dictionary(grouping: recent) { SessionStatus($0) }
                        groups = SessionStatus.allCases.compactMap { status in
                            byStatusInFolder[status].map { (status, $0) }
                        }
                    }
                    return SessionSection(id: "folder-\(key)", title: name,
                                          subtitle: isRepo ? (key as NSString).deletingLastPathComponent.tildePath : key.tildePath,
                                          groups: groups)
                }
                .sorted { $0.latest > $1.latest }
        }
    }

    /// Session view: sessions grouped by status. "Active only" leaves out done, archived and
    /// sessions idle for 14 days; otherwise archived ones from the last 14 days are added.
    private func sessionsByStatus() -> [(SessionStatus, [ClaudeSession])] {
        let cutoff = Date().addingTimeInterval(-Self.activeWindow)
        let query = search.trimmingCharacters(in: .whitespaces)
        let shown = sessions.filter { s in
            let status = SessionStatus(s)
            if onlyActive && (status == .done || status == .archived || s.lastActivity < cutoff) { return false }
            if status == .archived && s.lastActivity < cutoff { return false }
            if sessionsWithChangesOnly {
                let pending = pendingCount(for: s)
                if pending.local == 0 && pending.committed == 0 { return false }
            }
            guard !query.isEmpty else { return true }
            return s.title.localizedCaseInsensitiveContains(query) || s.anchorPath.localizedCaseInsensitiveContains(query)
        }
        let grouped = Dictionary(grouping: shown) { SessionStatus($0) }
        return SessionStatus.allCases.compactMap { status in
            guard let list = grouped[status], !list.isEmpty else { return nil }
            return (status, list.sorted { $0.lastActivity > $1.lastActivity })
        }
    }

    func matchesSearch(_ wt: Worktree, linked: [ClaudeSession]) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        if wt.path.localizedCaseInsensitiveContains(q) || (wt.branch ?? "").localizedCaseInsensitiveContains(q) { return true }
        return linked.contains { $0.title.localizedCaseInsensitiveContains(q) }
    }

    // MARK: Debug

    static func dump() async {
        let store = Store()
        let t0 = Date()
        await store.reloadSessions()
        await store.discoverRepos()
        let t1 = Date()
        await store.refreshAll()
        let t2 = Date()
        await store.updateEdits()
        let t3 = Date()
        await store.refreshHot()
        let t4 = Date()
        print(String(format: "sessions+discover %.2fs, refreshAll %.2fs, edits %.2fs, refreshHot %.2fs", t1.timeIntervalSince(t0), t2.timeIntervalSince(t1), t3.timeIntervalSince(t2), t4.timeIntervalSince(t3)))
        print("\(store.repos.count) repos, \(store.allWorktrees.count) worktrees, \(store.sessions.count) sessions, \(store.editsBySession.count) sessions with edits")
        let linked = store.sessionsByWorktree
        for repo in store.repos {
            let visible = repo.worktrees.filter { store.isActive($0, linked: linked[$0.path] ?? []) }
            guard !visible.isEmpty else { continue }
            print("\n## \(repo.name)  \(repo.path.tildePath)  base=\(repo.baseRef ?? "-")")
            for wt in visible {
                let s = store.states[wt.path] ?? WorktreeState()
                print("  \(wt.isMain ? "⌂" : "⎇") \(wt.displayName) [\(s.branch ?? "-")] local=\(s.localCount) committed=\(s.committedCount)/\(s.committed.count) files \(s.compareLabel) \(s.error ?? "")")
                let groups = store.sessionGroups(for: wt, linked: linked[wt.path] ?? [])
                for session in groups.shown {
                    print("      \(session.title)  · \(store.changeCount(for: session)) files")
                }
                if !groups.more.isEmpty { print("      … \(groups.more.count) more live sessions") }
            }
        }
    }

    // MARK: Actions

    func open(_ session: ClaudeSession) {
        NSWorkspace.shared.open(session.deepLink)
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openFile(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func openInTerminal(_ path: String) {
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
