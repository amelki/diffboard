import AppKit
import SwiftUI

@main
struct DiffboardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = Store()

    init() {
        // `Diffboard --dump` prints what the app sees and exits, without a window.
        if CommandLine.arguments.contains("--test-links") {
            OpenRequest.selfTest()
            exit(0)
        }
        if CommandLine.arguments.contains("--test-syntax") {
            Language.selfTest()
            exit(0)
        }
        if CommandLine.arguments.contains("--dump") || CommandLine.arguments.contains("--test-editor")
            || CommandLine.arguments.contains("--test-security") {
            var done = false
            Task { @MainActor in
                if CommandLine.arguments.contains("--test-security") {
                    await SecurityTest.run()
                } else if CommandLine.arguments.contains("--test-editor") {
                    await FileEditorModel.selfTest()
                } else {
                    await Store.dump()
                }
                done = true
            }
            while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup("Diffboard", id: "main") {
            ContentView()
                .environment(store)
                .frame(minWidth: 900, idealWidth: 1400, minHeight: 560, idealHeight: 860)
                .task {
                    delegate.store = store
                    await store.start()
                }
        }
        .defaultSize(width: 1400, height: 860)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Refresh") { Task { await store.refreshAll(); await store.updateEdits() } }
                    .keyboardShortcut("r")
                Button("Go to File…") { store.quickOpenShown = true }
                    .keyboardShortcut("p")
                    .disabled(store.selectedWorktree == nil)
            }
            FindCommands()
        }
        Settings {
            SettingsView().environment(store)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Links that arrive before the window is up (a link that launches the app) wait here.
    private var pending: [OpenRequest] = []
    var store: Store? {
        didSet {
            guard let store else { return }
            let requests = pending
            pending = []
            for r in requests { Task { @MainActor in await store.open(r) } }
        }
    }

    /// diffboard://open?path=… links. The link that launches the app goes the usual way (SwiftUI opens
    /// the main window, then `application(_:open:)`); once it runs, links come to `handleURLEvent`,
    /// which keeps SwiftUI from opening another main window for each one.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { if let request = OpenRequest(url: url) { route(request) } }
    }

    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string), let request = OpenRequest(url: url) else { return }
        route(request)
    }

    private func route(_ request: OpenRequest) {
        MainActor.assumeIsolated {
            if let store {
                Task { await store.open(request) }
            } else {
                pending.append(request)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURLEvent(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // SwiftUI ignores defaultSize with these split columns: size the window once, then macOS remembers it.
        guard !UserDefaults.standard.bool(forKey: "windowSized") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard let window = NSApp.windows.first(where: { $0.isVisible }), let screen = window.screen ?? NSScreen.main else { return }
            let area = screen.visibleFrame
            let size = NSSize(width: min(1400, area.width - 40), height: min(860, area.height - 40))
            window.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height), display: true)
            UserDefaults.standard.set(true, forKey: "windowSized")
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { FileEditorModel.saveAll() }
        return .terminateNow
    }
}

struct ContentView: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 320, max: 520)
        } content: {
            ChangesView()
                .navigationSplitViewColumnWidth(min: 260, ideal: 400, max: 700)
        } detail: {
            DiffView()
        }
        .sheet(isPresented: $store.quickOpenShown) {
            QuickOpenView().environment(store)
        }
        .toolbar {
            ToolbarItemGroup {
                Button {
                    store.quickOpenShown = true
                } label: {
                    Label("Go to File", systemImage: "magnifyingglass")
                }
                .help("Go to file (⌘P)")
                .disabled(store.selectedWorktree == nil)
                Button {
                    Task { await store.refreshAll(); await store.updateEdits() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh (⌘R)")
            }
        }
    }
}

struct SettingsView: View {
    @Environment(Store.self) private var store
    @State private var rootsText = ""

    var body: some View {
        Form {
            Section("Folders scanned for git repositories (one per line, 3 levels deep)") {
                TextEditor(text: $rootsText)
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 90)
                Button("Save and rescan") {
                    store.scanRoots = rootsText.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    Task { await store.discoverRepos(); await store.refreshAll() }
                }
            }
            Section("Hidden repositories") {
                if store.hiddenRepos.isEmpty {
                    Text("None. Right-click a repository header to hide it.").foregroundStyle(.secondary)
                }
                ForEach(store.hiddenRepos.sorted(), id: \.self) { path in
                    HStack {
                        Text(path.tildePath)
                        Spacer()
                        Button("Show") { store.hiddenRepos.remove(path); Task { await store.refreshAll() } }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 380)
        .onAppear { rootsText = store.scanRoots.joined(separator: "\n") }
    }
}
