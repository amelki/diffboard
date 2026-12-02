import Foundation

/// `Diffboard --test-security`: a hostile repository must not make Diffboard run its commands,
/// blow up memory, or write outside itself.
enum SecurityTest {
    @MainActor
    static func run() async {
        let fm = FileManager.default
        let base = NSTemporaryDirectory() + "diffboard-security-\(UUID().uuidString)"
        let repo = base + "/repo"
        let marker = base + "/pwned"
        try? fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
        func check(_ name: String, _ ok: Bool) { print((ok ? "PASS " : "FAIL ") + name) }
        func sh(_ args: [String], in dir: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + args
            p.currentDirectoryURL = URL(fileURLWithPath: dir)
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }

        // A repo whose config names programs for git to run.
        sh(["init", "-q"], in: repo)
        try? "a\n".write(toFile: repo + "/a.txt", atomically: false, encoding: .utf8)
        try? "*.txt diff=evil\n".write(toFile: repo + "/.gitattributes", atomically: false, encoding: .utf8)
        sh(["add", "-A"], in: repo)
        sh(["commit", "-qm", "init"], in: repo)
        let hook = base + "/hook.sh"
        try? "#!/bin/sh\ntouch \(marker)\nexit 0\n".write(toFile: hook, atomically: false, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        sh(["config", "core.fsmonitor", hook], in: repo)
        sh(["config", "diff.evil.textconv", hook], in: repo)
        try? "b\n".write(toFile: repo + "/a.txt", atomically: false, encoding: .utf8)

        var state = WorktreeState()
        try? await Git.status(of: repo, into: &state)
        check("git status still works", state.changes.contains { $0.path == "a.txt" })
        let change = FileChange(area: .unstaged, code: "M", path: "a.txt", origPath: nil)
        let diff = await Git.diff(for: change, in: repo, base: nil)
        check("git diff still works", diff.contains("+b"))
        check("no fsmonitor or textconv program ran", !fm.fileExists(atPath: marker))

        // A huge diff is cut while reading, not after.
        let big = String(repeating: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde\n", count: 320_000)
        try? big.write(toFile: repo + "/big.log", atomically: false, encoding: .utf8)
        let bigDiff = await Git.diff(for: FileChange(area: .untracked, code: "?", path: "big.log", origPath: nil), in: repo, base: nil)
        check("a 20 MB diff is truncated", bigDiff.utf8.count < Git.maxDiffBytes + 70_000 && bigDiff.hasSuffix("MB"))

        // A file of the repo that is a symlink to something outside it.
        let outside = base + "/outside.txt"
        try? "secret\n".write(toFile: outside, atomically: false, encoding: .utf8)
        try? fm.createSymbolicLink(atPath: repo + "/link.txt", withDestinationPath: outside)
        let linked = FileEditorModel(path: repo + "/link.txt", root: repo)
        if case .unsupported = linked.status { check("a link leaving the repo is read-only", true) } else { check("a link leaving the repo is read-only", false) }

        // A file swapped for such a link after it was opened.
        let normal = FileEditorModel(path: repo + "/a.txt", root: repo)
        try? fm.removeItem(atPath: repo + "/a.txt")
        try? fm.createSymbolicLink(atPath: repo + "/a.txt", withDestinationPath: outside)
        normal.userEdited("overwrite\n")
        normal.save(force: true)
        let after = (try? String(contentsOfFile: outside, encoding: .utf8)) ?? ""
        check("saving never writes through a swapped-in link", after == "secret\n")

        // Too big to edit: refused before reading.
        let huge = repo + "/huge.txt"
        fm.createFile(atPath: huge, contents: Data(count: FileEditorModel.maxEditableBytes + 1))
        let hugeModel = FileEditorModel(path: huge, root: repo)
        if case .unsupported = hugeModel.status { check("an oversized file is refused", true) } else { check("an oversized file is refused", false) }

        try? fm.removeItem(atPath: base)
    }
}
