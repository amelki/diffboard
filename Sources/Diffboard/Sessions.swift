import Foundation

/// Reads the Claude desktop app's Code sessions (one JSON file per session).
actor SessionLoader {
    /// The Claude desktop app's Code sessions; DIFFBOARD_CLAUDE_SESSIONS_DIR points elsewhere (demo, tests).
    static let root = ProcessInfo.processInfo.environment["DIFFBOARD_CLAUDE_SESSIONS_DIR"]
        ?? NSHomeDirectory() + "/Library/Application Support/Claude/claude-code-sessions"

    private struct Raw: Decodable {
        let sessionId: String
        let cliSessionId: String?
        let cwd: String?
        let title: String?
        let isArchived: Bool?
        let lastActivityAt: Double?
        let createdAt: Double?
        let worktreePath: String?
        let branch: String?
    }

    private var cache: [String: (Date, ClaudeSession?)] = [:]

    func load() -> [ClaudeSession] {
        let fm = FileManager.default
        var byId: [String: ClaudeSession] = [:]
        var seen = Set<String>()
        let accounts = (try? fm.contentsOfDirectory(atPath: Self.root)) ?? []
        for account in accounts {
            let accountDir = Self.root + "/" + account
            let orgs = (try? fm.contentsOfDirectory(atPath: accountDir)) ?? []
            for org in orgs where !org.contains(".bak") {
                let dir = accountDir + "/" + org
                let files = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
                for file in files where file.hasPrefix("local_") && file.hasSuffix(".json") {
                    let path = dir + "/" + file
                    seen.insert(path)
                    guard let session = read(path) else { continue }
                    if let existing = byId[session.id], existing.lastActivity >= session.lastActivity { continue }
                    byId[session.id] = session
                }
            }
        }
        cache = cache.filter { seen.contains($0.key) }
        return Array(byId.values)
    }

    private func read(_ path: String) -> ClaudeSession? {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
        if let (cachedAt, session) = cache[path], cachedAt == mtime { return session }
        var session: ClaudeSession?
        if let data = FileManager.default.contents(atPath: path),
           let raw = try? JSONDecoder().decode(Raw.self, from: data),
           let cwd = raw.cwd {
            let ms = raw.lastActivityAt ?? raw.createdAt ?? 0
            session = ClaudeSession(
                id: raw.sessionId,
                cliSessionId: raw.cliSessionId,
                cwd: cwd,
                worktreePath: raw.worktreePath,
                title: (raw.title?.isEmpty == false ? raw.title! : "Untitled session"),
                isArchived: raw.isArchived ?? false,
                lastActivity: Date(timeIntervalSince1970: ms / 1000),
                branch: raw.branch
            )
        }
        cache[path] = (mtime, session)
        return session
    }
}

/// Which files each session edited with Edit / Write / MultiEdit / NotebookEdit, read from the
/// Claude Code transcripts (~/.claude/projects/*/<cli session id>.jsonl). Transcripts are read
/// incrementally and the result is cached on disk, so only new lines are scanned.
actor EditIndex {
    struct Entry: Codable {
        var transcript: String
        var offset: UInt64
        var files: Set<String>
    }

    /// Claude Code transcripts; DIFFBOARD_CLAUDE_PROJECTS_DIR points elsewhere.
    static let projectsDir = ProcessInfo.processInfo.environment["DIFFBOARD_CLAUDE_PROJECTS_DIR"]
        ?? NSHomeDirectory() + "/.claude/projects"
    private let cacheURL: URL
    private var entries: [String: Entry] = [:]
    private var transcriptPaths: [String: String] = [:]

    init() {
        let dir = ProcessInfo.processInfo.environment["DIFFBOARD_CACHE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Diffboard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cacheURL = dir.appendingPathComponent("edit-index.json")
        if let data = try? Data(contentsOf: cacheURL),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = decoded
        }
    }

    /// Returns cli session id -> absolute paths it edited.
    func update(cliSessionIds: [String]) -> [String: Set<String>] {
        var changed = false
        var result: [String: Set<String>] = [:]
        var reindexed = false
        for cliId in cliSessionIds {
            var transcript = entries[cliId]?.transcript ?? transcriptPaths[cliId]
            if transcript == nil || !FileManager.default.fileExists(atPath: transcript!) {
                if !reindexed { reindexTranscripts(); reindexed = true }
                transcript = transcriptPaths[cliId]
            }
            guard let transcript else { continue }
            var entry = entries[cliId] ?? Entry(transcript: transcript, offset: 0, files: [])
            if entry.transcript != transcript { entry = Entry(transcript: transcript, offset: 0, files: []) }
            if let scan = Self.scan(path: transcript, from: entry.offset) {
                if scan.reset { entry.files = [] }
                if scan.offset != entry.offset || scan.reset {
                    entry.offset = scan.offset
                    entry.files.formUnion(scan.files)
                    entries[cliId] = entry
                    changed = true
                }
            }
            result[cliId] = entry.files
        }
        if changed, let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: cacheURL, options: .atomic)
        }
        return result
    }

    private func reindexTranscripts() {
        let fm = FileManager.default
        var paths: [String: String] = [:]
        for project in (try? fm.contentsOfDirectory(atPath: Self.projectsDir)) ?? [] {
            let dir = Self.projectsDir + "/" + project
            for file in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where file.hasSuffix(".jsonl") {
                paths[String(file.dropLast(6))] = dir + "/" + file
            }
        }
        transcriptPaths = paths
    }

    // MARK: Scanning

    private static let needles: [[UInt8]] = [
        Array(#""input":{"file_path":""#.utf8),
        Array(#""input":{"notebook_path":""#.utf8),
    ]
    private static let toolPrefixes: [[UInt8]] = ["Edit", "Write", "MultiEdit", "NotebookEdit"].map {
        Array("\"name\":\"\($0)\",".utf8)
    }

    struct ScanResult {
        let offset: UInt64
        let files: Set<String>
        let reset: Bool
    }

    static func scan(path: String, from offset: UInt64) -> ScanResult? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard let size = try? fh.seekToEnd() else { return nil }
        let reset = size < offset
        let start = reset ? 0 : offset
        if start == size { return ScanResult(offset: start, files: [], reset: false) }
        try? fh.seek(toOffset: start)
        var processed = start
        var carry = Data()
        var found = Set<String>()
        while let chunk = try? fh.read(upToCount: 16 << 20), !chunk.isEmpty {
            carry.append(chunk)
            guard let nl = carry.lastIndex(of: 10) else { continue }
            let complete = carry[carry.startIndex...nl]
            complete.withUnsafeBytes { find(in: $0, into: &found) }
            processed += UInt64(complete.count)
            carry = Data(carry[(nl + 1)...])
        }
        return ScanResult(offset: processed, files: found, reset: reset)
    }

    private static func find(in buffer: UnsafeRawBufferPointer, into found: inout Set<String>) {
        guard let base = buffer.baseAddress else { return }
        let total = buffer.count
        for needle in needles {
            var pos = 0
            while pos < total {
                let hit = needle.withUnsafeBytes { n -> UnsafeMutableRawPointer? in
                    memmem(base + pos, total - pos, n.baseAddress!, n.count)
                }
                guard let hit else { break }
                let at = base.distance(to: UnsafeRawPointer(hit))
                pos = at + needle.count
                let isEdit = toolPrefixes.contains { prefix in
                    at >= prefix.count && prefix.withUnsafeBytes { p in
                        memcmp(base + at - prefix.count, p.baseAddress!, prefix.count) == 0
                    }
                }
                guard isEdit else { continue }
                // Read the JSON string value.
                var end = pos
                var escaped = false
                while end < total {
                    let byte = buffer[end]
                    if escaped { escaped = false }
                    else if byte == UInt8(ascii: "\\") { escaped = true }
                    else if byte == UInt8(ascii: "\"") { break }
                    end += 1
                }
                guard end < total, end > pos else { continue }
                let raw = Data(bytes: base + pos, count: end - pos)
                if let value = decodeJSONString(raw) { found.insert(value) }
                pos = end
            }
        }
    }

    private static func decodeJSONString(_ raw: Data) -> String? {
        if !raw.contains(UInt8(ascii: "\\")) { return String(decoding: raw, as: UTF8.self) }
        var quoted = Data([UInt8(ascii: "\"")])
        quoted.append(raw)
        quoted.append(UInt8(ascii: "\""))
        return (try? JSONSerialization.jsonObject(with: quoted, options: .fragmentsAllowed)) as? String
    }
}
