import Foundation

enum ChangeArea: String, CaseIterable, Hashable, Sendable {
    case conflicted, staged, unstaged, untracked, committed

    var title: String {
        switch self {
        case .conflicted: "Conflicts"
        case .staged: "Staged"
        case .unstaged: "Changes"
        case .untracked: "Unversioned Files"
        case .committed: "Committed"
        }
    }
}

struct FileChange: Hashable, Sendable, Identifiable {
    let area: ChangeArea
    /// M A D R C T U ?
    let code: Character
    let path: String
    let origPath: String?

    var id: String { area.rawValue + ":" + path }
    var isDirectory: Bool { path.hasSuffix("/") }
    var trimmedPath: String { isDirectory ? String(path.dropLast()) : path }
    var name: String { (trimmedPath as NSString).lastPathComponent + (isDirectory ? "/" : "") }
}

struct Worktree: Hashable, Sendable, Identifiable {
    let path: String
    let repoPath: String
    let head: String
    let branch: String?
    let isMain: Bool

    var id: String { path }
    /// The worktree's own folder, or its parent when the folder is just the repo's name
    /// (Codex puts them in ~/.codex/worktrees/<name>/<repo>).
    var folderName: String {
        let name = (path as NSString).lastPathComponent
        if !isMain && name == (repoPath as NSString).lastPathComponent {
            return ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        }
        return name
    }

    /// What the sidebar shows: the branch for the main checkout, the folder for a linked worktree.
    var displayName: String {
        if isMain { return branch ?? "detached" }
        return folderName
    }

    /// The branch, when it says something the folder name does not.
    var secondaryBranch: String? {
        if isMain { return nil }
        guard let branch else { return "detached \(head.prefix(8))" }
        if branch == folderName || branch.hasSuffix("/" + folderName) || branch == "worktree-" + folderName {
            return nil
        }
        return branch
    }
}

struct Repo: Identifiable, Sendable {
    let path: String
    var worktrees: [Worktree]
    /// Ref the committed changes of a branch are compared to (origin/main usually).
    var baseRef: String?

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var defaultBranch: String? {
        guard let baseRef else { return nil }
        return baseRef.hasPrefix("origin/") ? String(baseRef.dropFirst(7)) : baseRef
    }
}

struct WorktreeState: Sendable {
    var branch: String?
    var upstream: String?
    var aheadUpstream = 0
    var behindUpstream = 0
    var changes: [FileChange] = []
    var compareBase: String?
    var compareLabel = ""
    var committedCount = 0
    var committed: [FileChange] = []
    var error: String?
    /// Latest modification of a changed file, or of the last commit ahead of the base.
    var lastTouched: Date?

    var localCount: Int { changes.count }
    var isEmpty: Bool { changes.isEmpty && committedCount == 0 }
}

struct ClaudeSession: Identifiable, Hashable, Sendable {
    let id: String
    let cliSessionId: String?
    let cwd: String
    let worktreePath: String?
    let title: String
    let isArchived: Bool
    let lastActivity: Date
    let branch: String?

    var anchorPath: String { worktreePath ?? cwd }
    var deepLink: URL { URL(string: "claude://code/continue?session=\(id)")! }

    /// Leading status emoji of the title (⏳, 🚀, ✅…), if any.
    var statusEmoji: String? {
        guard let first = title.first, !first.isASCII else { return nil }
        return String(first)
    }

    var titleWithoutEmoji: String {
        guard statusEmoji != nil else { return title }
        return String(title.dropFirst()).trimmingCharacters(in: .whitespaces)
    }
}

enum DetailMode: String {
    case diff, file
}

enum ChangesMode: String {
    case changes, all
}

enum SidebarMode: String {
    case worktrees, sessions
}

enum SessionGrouping: String {
    case folder, status
}

enum SessionOrder: String {
    case status, recent
}

struct SessionSection: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    /// Sub-groups shown inside the section; a nil status means no sub-header.
    let groups: [(status: SessionStatus?, sessions: [ClaudeSession])]

    var count: Int { groups.reduce(0) { $0 + $1.sessions.count } }
    var latest: Date { groups.flatMap(\.sessions).map(\.lastActivity).max() ?? .distantPast }
}

/// Status groups of the session view, read from a leading emoji in the session title
/// (⏳ in progress, ⚠️ blocked, 🚀 waiting for the build, 📤 waiting for a reply, 🖥️ monitoring, ⏸️ paused, 🗂️ exploration, ✅ done).
enum SessionStatus: Int, CaseIterable {
    case inProgress, blocked, waitingBuild, waitingReply, monitoring, paused, exploration, other, done, archived

    var title: String {
        switch self {
        case .inProgress: "⏳ In progress"
        case .blocked: "⚠️ Blocked"
        case .waitingBuild: "🚀 Waiting for the build"
        case .waitingReply: "📤 Waiting for a reply"
        case .monitoring: "🖥️ Monitoring"
        case .paused: "⏸️ Paused"
        case .exploration: "🗂️ Exploration"
        case .other: "Other"
        case .done: "✅ Done"
        case .archived: "Archived"
        }
    }

    init(_ session: ClaudeSession) {
        if session.isArchived { self = .archived; return }
        switch session.statusEmoji {
        case "⏳": self = .inProgress
        case "⚠️", "⚠": self = .blocked
        case "🚀": self = .waitingBuild
        case "📤": self = .waitingReply
        case "🖥️", "🖥": self = .monitoring
        case "⏸️", "⏸": self = .paused
        case "🗂️", "🗂": self = .exploration
        case "✅": self = .done
        default: self = .other
        }
    }
}

enum SidebarItem: Hashable {
    case worktree(String)
    case session(String)
}

extension String {
    var tildePath: String {
        let home = NSHomeDirectory()
        return hasPrefix(home) ? "~" + dropFirst(home.count) : self
    }
}
