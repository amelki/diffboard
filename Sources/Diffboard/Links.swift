import AppKit
import SwiftUI

/// A `diffboard://open?path=/abs/file&line=12` link: opens a file in the editor, ready to type in.
/// A Claude session that wants you to edit a file can hand you one of these.
struct OpenRequest: Equatable {
    let path: String
    let line: Int?

    /// Accepts `diffboard://open?path=…[&line=N]`, and also `diffboard://open/abs/path` and
    /// `diffboard:///abs/path`. The path may start with `~`, and may end with `:N` for the line.
    init?(url: URL) {
        guard url.scheme?.lowercased() == "diffboard",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = comps.queryItems ?? []
        var raw = items.first { $0.name == "path" || $0.name == "file" }?.value ?? ""
        if raw.isEmpty {
            raw = comps.path
            // diffboard://~/x puts the tilde in the host.
            if comps.host == "~" { raw = "~" + raw }
        }
        var line = items.first { $0.name == "line" }?.value.flatMap { Int($0) }
        if line == nil, let colon = raw.lastIndex(of: ":"), let n = Int(raw[raw.index(after: colon)...]) {
            line = n
            raw = String(raw[..<colon])
        }
        raw = (raw as NSString).expandingTildeInPath
        guard raw.hasPrefix("/") else { return nil }
        path = (raw as NSString).standardizingPath
        self.line = line.flatMap { $0 > 0 ? $0 : nil }
    }

    /// `Diffboard --test-links`.
    static func selfTest() {
        func check(_ name: String, _ link: String, _ path: String?, _ line: Int? = nil) {
            let r = URL(string: link).flatMap(OpenRequest.init(url:))
            let ok = r?.path == path && r?.line == line
            print((ok ? "PASS " : "FAIL ") + name + (ok ? "" : " -> \(String(describing: r))"))
        }
        let home = NSHomeDirectory()
        check("query path", "diffboard://open?path=/tmp/a.md", "/tmp/a.md")
        check("query path and line", "diffboard://open?path=/tmp/a.md&line=12", "/tmp/a.md", 12)
        check("percent-encoded spaces", "diffboard://open?path=/tmp/my%20dir/a.md", "/tmp/my dir/a.md")
        check("tilde", "diffboard://open?path=~/.claude/CLAUDE.md", home + "/.claude/CLAUDE.md")
        check("path:line", "diffboard://open?path=/tmp/a.swift:40", "/tmp/a.swift", 40)
        check("path in the URL", "diffboard://open/tmp/a.md", "/tmp/a.md")
        check("no host", "diffboard:///tmp/a.md", "/tmp/a.md")
        check("dot-dot is resolved", "diffboard://open?path=/tmp/x/../a.md", "/tmp/a.md")
        check("relative path refused", "diffboard://open?path=a.md", nil)
        check("other scheme refused", "https://open?path=/tmp/a.md", nil)
        check("line 0 ignored", "diffboard://open?path=/tmp/a.md&line=0", "/tmp/a.md")
    }
}

/// Where the editor should put the caret once the file is on screen.
struct LineJump: Equatable {
    let path: String
    let line: Int?
    let id = UUID()
}

// MARK: - Routing

extension Store {
    /// A file inside a worktree opens in the main window, selected in All files, in the editor.
    /// Any other file (~/.claude/CLAUDE.md…) opens in a window of its own.
    func open(_ request: OpenRequest) async {
        while loading { try? await Task.sleep(for: .milliseconds(100)) }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: request.path, isDirectory: &isDir), isDir.boolValue {
            if let wt = worktree(containing: request.path + "/x") {
                selection = .worktree(wt.path)
                Self.showMainWindow()
            }
            return
        }
        guard let wt = worktree(containing: request.path) else {
            lineJump = LineJump(path: request.path, line: request.line)
            StandaloneEditor.open(request.path, store: self)
            return
        }
        let rel = relativePath(of: request.path, in: wt)
        selection = .worktree(wt.path)
        detailMode = .file
        if states[wt.path] == nil { await refreshSelected() }
        lineJump = LineJump(path: wt.path + "/" + rel, line: request.line)
        await showInBrowser(rel)
        Self.showMainWindow()
    }

    /// The deepest worktree of a visible repo holding this file, symlinked folders resolved.
    func worktree(containing path: String) -> Worktree? {
        let candidates = [path, Self.resolvingFolder(path)]
        let visible = repos.filter { !hiddenRepos.contains($0.path) }.flatMap(\.worktrees)
        return visible
            .filter { wt in candidates.contains { $0.hasPrefix(wt.path + "/") || $0.hasPrefix(Self.resolving(wt.path) + "/") } }
            .max { $0.path.count < $1.path.count }
    }

    private func relativePath(of path: String, in wt: Worktree) -> String {
        for base in [wt.path, Self.resolving(wt.path)] {
            for p in [path, Self.resolvingFolder(path)] where p.hasPrefix(base + "/") {
                return String(p.dropFirst(base.count + 1))
            }
        }
        return (path as NSString).lastPathComponent
    }

    nonisolated private static func resolving(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// The file's folder with symlinks resolved, the file itself left as is.
    nonisolated private static func resolvingFolder(_ path: String) -> String {
        resolving((path as NSString).deletingLastPathComponent) + "/" + (path as NSString).lastPathComponent
    }

    static func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        let main = NSApp.windows.first { $0.canBecomeMain && !StandaloneEditor.isStandalone($0) }
        if main?.isMiniaturized == true { main?.deminiaturize(nil) }
        main?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - A file outside every repository

@MainActor
enum StandaloneEditor {
    private static var windows: [String: NSWindow] = [:]

    static func isStandalone(_ window: NSWindow) -> Bool { windows.values.contains(window) }

    static func open(_ path: String, store: Store) {
        NSApp.activate(ignoringOtherApps: true)
        if let window = windows[path] {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false  // else macOS brings it back at launch as a second main window
        window.title = (path as NSString).lastPathComponent
        window.subtitle = ((path as NSString).deletingLastPathComponent).tildePath
        window.representedURL = URL(fileURLWithPath: path)
        window.contentViewController = NSHostingController(rootView: StandaloneEditorView(path: path).environment(store))
        window.setContentSize(NSSize(width: 900, height: 680))
        window.setFrameAutosaveName("StandaloneEditor")
        if windows.isEmpty { window.center() } else { window.cascadeTopLeft(from: NSPoint(x: 40, y: 40)) }
        windows[path] = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { _ = windows.removeValue(forKey: path) }
        }
        window.makeKeyAndOrderFront(nil)
    }
}

struct StandaloneEditorView: View {
    let path: String
    @State private var tick = 0
    @State private var status = EditorStatus()
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                let icon = Theme.fileIcon((path as NSString).lastPathComponent)
                Image(systemName: icon.symbol).foregroundStyle(icon.color)
                Text(path.tildePath)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
                if !status.label.isEmpty { Badge(text: status.label, color: status.color) }
                Spacer()
                Text("Autosave").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            Theme.hairline.frame(height: 0.5)
            // The file's own folder as root: a symlink to anywhere is fine here, it is the file asked for.
            FileEditorView(path: path, root: nil, tick: tick)
                .onPreferenceChange(EditorStatusKey.self) { status = $0 }
        }
        .frame(minWidth: 480, minHeight: 300)
        .onReceive(timer) { _ in tick += 1 }
    }
}
