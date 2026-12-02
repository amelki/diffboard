import Foundation

struct CommandError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum Shell {
    /// Runs a process off the main thread and returns its stdout. With `maxBytes`, stops reading
    /// (and terminates the process) once that much has come in, and returns what was read.
    static func run(_ executable: String, _ args: [String], cwd: String?, okCodes: Set<Int32> = [0],
                    input: Data? = nil, maxBytes: Int? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: executable)
                p.arguments = args
                if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
                var env = ProcessInfo.processInfo.environment
                // Never take index.lock: sessions are committing in these checkouts.
                env["GIT_OPTIONAL_LOCKS"] = "0"
                env["GIT_TERMINAL_PROMPT"] = "0"
                env["GIT_PAGER"] = "cat"
                p.environment = env
                let out = Pipe()
                let err = Pipe()
                p.standardOutput = out
                p.standardError = err
                let inPipe = input.map { _ in Pipe() }
                if let inPipe { p.standardInput = inPipe } else { p.standardInput = FileHandle.nullDevice }
                do { try p.run() } catch {
                    cont.resume(throwing: error)
                    return
                }
                if let inPipe, let input {
                    DispatchQueue.global(qos: .utility).async {
                        try? inPipe.fileHandleForWriting.write(contentsOf: input)
                        try? inPipe.fileHandleForWriting.close()
                    }
                }
                var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    errData = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                var data = Data()
                var truncated = false
                let reader = out.fileHandleForReading
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    data.append(chunk)
                    if let maxBytes, data.count > maxBytes {
                        truncated = true
                        p.terminate()
                        break
                    }
                }
                group.wait()
                p.waitUntilExit()
                if truncated || okCodes.contains(p.terminationStatus) {
                    cont.resume(returning: data)
                } else {
                    let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    cont.resume(throwing: CommandError(message: msg.isEmpty ? "git exited \(p.terminationStatus)" : msg))
                }
            }
        }
    }
}

enum Git {
    static let executable = "/usr/bin/git"

    /// Settings forced on every call. A repository's own .git/config can name programs for git to
    /// run (an fsmonitor hook, hooks); Diffboard runs git on its own in every repo it finds, so those
    /// are switched off. Diffs also run with --no-ext-diff and --no-textconv (see `diff`).
    static let safeConfig = [
        "-c", "core.quotepath=off",
        "-c", "color.ui=never",
        "-c", "core.fsmonitor=false",
        "-c", "core.hooksPath=/dev/null",
        "-c", "core.pager=cat",
    ]

    static func run(_ args: [String], in dir: String, ok: Set<Int32> = [0], input: Data? = nil, maxBytes: Int? = nil) async throws -> Data {
        try await Shell.run(executable, safeConfig + args, cwd: dir, okCodes: ok, input: input, maxBytes: maxBytes)
    }

    /// Which of these paths (relative to the worktree) git ignores.
    static func ignored(_ paths: [String], in worktree: String) async -> Set<String> {
        guard !paths.isEmpty else { return [] }
        var input = Data()
        for path in paths {
            input.append(contentsOf: Array(path.utf8))
            input.append(0)
        }
        guard let data = try? await run(["check-ignore", "-z", "--stdin"], in: worktree, ok: [0, 1], input: input) else { return [] }
        return Set(tokens(data))
    }

    /// Every file of the worktree for Go to file: tracked, untracked, and ignored files outside
    /// ignored folders (a local .env-style config yes, node_modules/ no).
    static func allFiles(in worktree: String) async -> [String] {
        async let normal = run(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], in: worktree)
        async let ignoredFiles = run(["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"], in: worktree)
        var files = Set((try? await normal).map(tokens) ?? [])
        for path in (try? await ignoredFiles).map(tokens) ?? [] where !path.hasSuffix("/") { files.insert(path) }
        return files.sorted()
    }

    static func text(_ args: [String], in dir: String, ok: Set<Int32> = [0]) async throws -> String {
        String(decoding: try await run(args, in: dir, ok: ok), as: UTF8.self)
    }

    private static func tokens(_ data: Data) -> [String] {
        data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: Worktrees

    static func worktrees(repo: String) async -> [Worktree] {
        guard let out = try? await text(["worktree", "list", "--porcelain"], in: repo) else {
            return [Worktree(path: repo, repoPath: repo, head: "", branch: nil, isMain: true)]
        }
        var result: [Worktree] = []
        for block in out.components(separatedBy: "\n\n") {
            var path: String?
            var head = ""
            var branch: String?
            var skip = false
            for line in block.split(separator: "\n") {
                if line.hasPrefix("worktree ") { path = String(line.dropFirst(9)) }
                else if line.hasPrefix("HEAD ") { head = String(line.dropFirst(5)) }
                else if line.hasPrefix("branch ") {
                    var b = String(line.dropFirst(7))
                    if b.hasPrefix("refs/heads/") { b = String(b.dropFirst(11)) }
                    branch = b
                }
                else if line == "bare" || line.hasPrefix("prunable") { skip = true }
            }
            guard let p = path, !skip, FileManager.default.fileExists(atPath: p) else { continue }
            result.append(Worktree(path: p, repoPath: repo, head: head, branch: branch, isMain: p == repo))
        }
        return result
    }

    static func baseRef(repo: String) async -> String? {
        // What the main checkout tracks wins: a local origin/HEAD can be stale (e.g. master while the remote moved to main).
        if let s = try? await text(["rev-parse", "--abbrev-ref", "@{upstream}"], in: repo) {
            let ref = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if ref == "origin/main" || ref == "origin/master" { return ref }
        }
        if let s = try? await text(["rev-parse", "--abbrev-ref", "origin/HEAD"], in: repo) {
            let ref = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ref.isEmpty && ref != "origin/HEAD" { return ref }
        }
        for candidate in ["origin/main", "origin/master", "main", "master"] {
            if (try? await run(["rev-parse", "--verify", "--quiet", candidate + "^{commit}"], in: repo)) != nil {
                return candidate
            }
        }
        return nil
    }

    // MARK: Status

    private static let conflictCodes: Set<String> = ["DD", "AU", "UD", "UA", "DU", "AA", "UU"]

    static func status(of worktree: String, into state: inout WorktreeState) async throws {
        let data = try await run(["status", "--porcelain=v1", "-z", "-b", "--untracked-files=normal"], in: worktree)
        let toks = tokens(data)
        var changes: [FileChange] = []
        var i = 0
        while i < toks.count {
            let t = toks[i]
            i += 1
            if t.hasPrefix("## ") {
                parseHeader(String(t.dropFirst(3)), into: &state)
                continue
            }
            guard t.count > 3 else { continue }
            let xy = String(t.prefix(2))
            let x = xy.first!
            let y = xy.last!
            let path = String(t.dropFirst(3))
            if xy == "??" {
                changes.append(FileChange(area: .untracked, code: "?", path: path, origPath: nil))
                continue
            }
            if xy == "!!" { continue }
            if conflictCodes.contains(xy) {
                changes.append(FileChange(area: .conflicted, code: "U", path: path, origPath: nil))
                continue
            }
            var orig: String?
            if x == "R" || x == "C" {
                if i < toks.count { orig = toks[i]; i += 1 }
            }
            if x != " " {
                changes.append(FileChange(area: .staged, code: x, path: path, origPath: orig))
            }
            if y != " " {
                changes.append(FileChange(area: .unstaged, code: y, path: path, origPath: nil))
            }
        }
        state.changes = changes
    }

    private static func parseHeader(_ header: String, into state: inout WorktreeState) {
        var h = Substring(header)
        var tracking = Substring("")
        if let r = h.range(of: " [") {
            tracking = h[r.upperBound...].dropLast()
            h = h[..<r.lowerBound]
        }
        state.upstream = nil
        if h.hasPrefix("No commits yet on ") {
            state.branch = String(h.dropFirst("No commits yet on ".count))
        } else if h.hasPrefix("HEAD (no branch)") {
            state.branch = nil
        } else {
            let parts = h.components(separatedBy: "...")
            state.branch = parts[0]
            if parts.count > 1 { state.upstream = parts[1] }
        }
        state.aheadUpstream = 0
        state.behindUpstream = 0
        for part in tracking.split(separator: ",") {
            let words = part.trimmingCharacters(in: .whitespaces).split(separator: " ")
            guard words.count == 2, let n = Int(words[1]) else { continue }
            if words[0] == "ahead" { state.aheadUpstream = n }
            if words[0] == "behind" { state.behindUpstream = n }
        }
    }

    /// Latest mtime among the changed files (at most 300 looked at).
    static func latestModification(of changes: [FileChange], in worktree: String) -> Date? {
        let fm = FileManager.default
        var latest: Date?
        for change in changes.prefix(300) {
            let path = worktree + "/" + change.trimmedPath
            guard let date = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { continue }
            if latest == nil || date > latest! { latest = date }
        }
        return latest
    }

    static func headCommitDate(in worktree: String) async -> Date? {
        guard let s = try? await text(["log", "-1", "--format=%ct", "HEAD"], in: worktree),
              let ts = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    // MARK: Committed on the branch

    static func committed(in worktree: String, base: String) async -> (Int, [FileChange]) {
        guard let countText = try? await text(["rev-list", "--count", "\(base)..HEAD"], in: worktree),
              let count = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)), count > 0
        else { return (0, []) }
        guard let data = try? await run(["diff", "--no-ext-diff", "--name-status", "-z", "-M", "\(base)...HEAD"], in: worktree)
        else { return (count, []) }
        let toks = tokens(data)
        var files: [FileChange] = []
        var i = 0
        while i < toks.count {
            let status = toks[i]
            i += 1
            guard let code = status.first else { continue }
            if code == "R" || code == "C" {
                guard i + 1 < toks.count else { break }
                files.append(FileChange(area: .committed, code: code, path: toks[i + 1], origPath: toks[i]))
                i += 2
            } else {
                guard i < toks.count else { break }
                files.append(FileChange(area: .committed, code: code, path: toks[i], origPath: nil))
                i += 1
            }
        }
        return (count, files)
    }

    // MARK: Diff

    static let maxDiffBytes = 4 << 20

    static func diff(for change: FileChange, in worktree: String, base: String?) async -> String {
        let paths = [change.origPath, change.path].compactMap { $0 }
        do {
            let data: Data
            switch change.area {
            case .staged:
                data = try await run(["diff", "--no-ext-diff", "--no-textconv", "--cached", "-M", "--"] + paths, in: worktree, maxBytes: maxDiffBytes)
            case .unstaged, .conflicted:
                data = try await run(["diff", "--no-ext-diff", "--no-textconv", "--", change.path], in: worktree, maxBytes: maxDiffBytes)
            case .untracked:
                if change.isDirectory {
                    let list = try await text(["ls-files", "--others", "--exclude-standard", "--", change.path], in: worktree)
                    let files = list.split(separator: "\n")
                    return "# \(files.count) untracked files in \(change.path)\n" + files.prefix(2000).joined(separator: "\n")
                }
                data = try await run(["diff", "--no-ext-diff", "--no-textconv", "--no-index", "--", "/dev/null", change.path], in: worktree, ok: [0, 1], maxBytes: maxDiffBytes)
            case .committed:
                guard let base else { return "" }
                data = try await run(["diff", "--no-ext-diff", "--no-textconv", "-M", "\(base)...HEAD", "--"] + paths, in: worktree, maxBytes: maxDiffBytes)
            }
            if data.count > maxDiffBytes {
                return String(decoding: data.prefix(maxDiffBytes), as: UTF8.self) + "\n… diff truncated at \(maxDiffBytes / 1024 / 1024) MB"
            }
            return String(decoding: data, as: UTF8.self)
        } catch {
            return "# git failed: \(error.localizedDescription)"
        }
    }
}

/// Runs `body` over `items` with at most `limit` running at once, keeping the order.
func concurrentMap<T: Sendable, R: Sendable>(_ items: [T], limit: Int, _ body: @escaping @Sendable (T) async -> R) async -> [R] {
    await withTaskGroup(of: (Int, R).self) { group in
        var results = [R?](repeating: nil, count: items.count)
        var next = 0
        func add() {
            guard next < items.count else { return }
            let index = next
            let item = items[index]
            group.addTask { (index, await body(item)) }
            next += 1
        }
        for _ in 0..<min(limit, items.count) { add() }
        while let (index, value) = await group.next() {
            results[index] = value
            add()
        }
        return results.map { $0! }
    }
}
