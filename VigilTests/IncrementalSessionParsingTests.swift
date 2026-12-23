import Foundation
import Testing
@testable import Vigil

@Suite("IncrementalSessionParsing")
struct IncrementalSessionParsingTests {

    // MARK: - Equivalence With a Full Parse

    @Test("a file grown in uneven steps parses the same as a full parse at every step",
          arguments: [1 << 20, 64, 3])
    func grownFileMatchesFullParse(chunkSize: Int) throws {
        let bytes = Array(Self.fixture.utf8)
        let file = try TempFile("")
        let reader = IncrementalJSONLReader<AISessionLog>(chunkSize: chunkSize)

        var cuts = Self.unevenCuts(totalLength: bytes.count)
        cuts.append(bytes.count)
        var written = 0
        var stepsCheckedWithSession = 0
        for cut in cuts where cut > written {
            try file.append(Data(bytes[written..<cut]))
            written = cut

            let incremental = parse(file.path, reader: reader)
            let full = parse(file.path, reader: IncrementalJSONLReader())
            #expect(incremental == full, "diverged after \(written) of \(bytes.count) bytes")
            if full != nil { stepsCheckedWithSession += 1 }
        }

        // The steps really did cover a growing session, not only empty prefixes.
        #expect(stepsCheckedWithSession > 20)
        let final = try #require(parse(file.path, reader: reader))
        #expect(final.humanTurns == 6)
        #expect(final.assistantTurns == 6)
    }

    @Test("a file grown one whole line at a time matches a full parse")
    func grownByLinesMatchesFullParse() throws {
        let file = try TempFile("")
        let reader = IncrementalJSONLReader<AISessionLog>()
        for line in Self.fixture.split(separator: "\n", omittingEmptySubsequences: false) {
            try file.append(line + "\n")
            #expect(parse(file.path, reader: reader) == parse(file.path, reader: IncrementalJSONLReader()))
        }
    }

    // MARK: - Full Parse Semantics

    @Test("full parse folds every field the way the line-by-line parser always has")
    func fullParseGolden() throws {
        let file = try TempFile(Self.fixture)
        let session = try #require(ClaudeCodeAdapter.parseSession(
            filePath: file.path, sessionID: "golden", projectPath: "/p"))

        #expect(session.id == "golden")
        #expect(session.projectPath == "/p")
        #expect(session.humanTurns == 6)
        #expect(session.assistantTurns == 6)
        // First gitBranch seen wins, even though later lines carry another.
        #expect(session.gitBranch == "main")
        // Earliest and latest timestamps, regardless of line order.
        #expect(session.startedAt == Self.date("2026-06-11T11:59:00Z"))
        #expect(session.endedAt == Self.date("2026-06-11T12:30:00.500Z"))
        #expect(session.tokens.input == 600)
        #expect(session.tokens.output == 300)
        #expect(session.tokens.cacheCreation == 60)
        #expect(session.tokens.cacheRead == 1200)
        #expect(session.modelsUsed == ["claude-sonnet-4-6", "claude-opus-4-6"])
        #expect(session.toolsUsed == [
            "Bash": 2, "Read": 1, "Write": 1, "Edit": 1, "MultiEdit": 1, "Grep": 1,
            "Glob": 1, "WebFetch": 1, "WebSearch": 1, "Agent": 1,
            "mcp__claude_ai_Gmail__search": 1,
        ])
        #expect(session.bashCommands == ["swift build", "echo 'naïve café 🦊' | wc -c"])
        #expect(session.filesTouched == [
            AIFileTouched(path: "/src/Ünïcode.swift", action: .read),
            AIFileTouched(path: "/src/new.swift", action: .write),
            AIFileTouched(path: "/src/app.swift", action: .edit),
            AIFileTouched(path: "/src/a.swift", action: .multiEdit),
            AIFileTouched(path: "/src/b.swift", action: .multiEdit),
        ])
        #expect(session.webFetches == ["https://example.com/日本"])
        #expect(session.webSearches == ["swift async stream"])
        #expect(session.mcpCalls == [AIMCPCall(serverName: "claude_ai_Gmail", toolName: "search")])
        #expect(session.subagentSpawns.map(\.description) == ["Explore codebase"])
        #expect(session.searchOperations.map(\.pattern) == ["TODO", "**/*.swift"])
    }

    @Test("a file with no user or assistant turns is not a session")
    func noTurns() throws {
        let file = try TempFile(Self.line(["type": "summary", "summary": "nothing yet"]) + "\n")
        #expect(ClaudeCodeAdapter.parseSession(filePath: file.path, sessionID: "s", projectPath: "/p") == nil)
    }

    // MARK: - Directory Scans

    @Test("an unfiltered scan drops saved state for deleted session files")
    func scanDropsDeletedFiles() throws {
        let root = try TempFile("", name: "placeholder")
        defer { withExtendedLifetime(root) {} }
        let projects = root.directory.appendingPathComponent("projects")
        let app = projects.appendingPathComponent("-Users-dev-app")
        let other = projects.appendingPathComponent("-Users-dev-other")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

        let s1 = app.appendingPathComponent("s1.jsonl").path
        let s2 = app.appendingPathComponent("s2.jsonl").path
        let s3 = other.appendingPathComponent("s3.jsonl").path
        for path in [s1, s2, s3] {
            try Data(Self.userLine.utf8).write(to: URL(fileURLWithPath: path))
        }

        let reader = IncrementalJSONLReader<AISessionLog>()
        let scan = { (filter: String?) in
            ClaudeCodeAdapter.parseSessions(in: projects.path, projectFilter: filter, reader: reader)
        }

        #expect(scan(nil).count == 3)
        #expect(reader.trackedPaths == [s1, s2, s3])

        try FileManager.default.removeItem(atPath: s2)
        let afterDelete = scan(nil)
        #expect(Set(afterDelete.map(\.id)) == ["s1", "s3"])
        #expect(reader.trackedPaths == [s1, s3])

        // A filtered scan only sees some projects, so it must not prune the rest.
        #expect(scan("other").map(\.id) == ["s3"])
        #expect(reader.trackedPaths == [s1, s3])

        // Appends are picked up by the next scan.
        try FileHandle(forWritingTo: URL(fileURLWithPath: s1)).appendAndClose(Self.userLine)
        let s1Session = try #require(scan(nil).first { $0.id == "s1" })
        #expect(s1Session.humanTurns == 2)

        // If the projects directory goes away, so does all saved state.
        try FileManager.default.removeItem(at: projects)
        #expect(scan(nil).isEmpty)
        #expect(reader.trackedPaths.isEmpty)
    }

    // MARK: - Helpers

    private func parse(_ path: String, reader: IncrementalJSONLReader<AISessionLog>) -> SessionSummary? {
        ClaudeCodeAdapter.parseSession(filePath: path, sessionID: "s", projectPath: "/p", reader: reader)
            .map(SessionSummary.init)
    }

    /// Deterministic, uneven cut points (1 to 97 bytes apart), so cuts land
    /// mid-line, mid-JSON-string and inside multi-byte characters.
    private static func unevenCuts(totalLength: Int) -> [Int] {
        var cuts: [Int] = []
        var position = 0
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        while position < totalLength {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            position += Int(seed >> 33) % 97 + 1
            cuts.append(min(position, totalLength))
        }
        return cuts
    }

    private static func date(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = string.contains(".")
            ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return formatter.date(from: string)
    }

    private static func line(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func toolUse(_ name: String, _ input: [String: Any]) -> [String: Any] {
        ["type": "tool_use", "name": name, "input": input]
    }

    private static func assistant(_ timestamp: String, model: String, branch: String? = nil,
                                  usage: [String: Int], tools: [[String: Any]]) -> String {
        var entry: [String: Any] = [
            "type": "assistant",
            "timestamp": timestamp,
            "message": [
                "model": model,
                "usage": usage,
                "content": [["type": "text", "text": "Working on it… ✓"]] + tools,
            ] as [String: Any],
        ]
        if let branch { entry["gitBranch"] = branch }
        return line(entry)
    }

    private static func user(_ timestamp: String, text: String, branch: String? = nil) -> String {
        var entry: [String: Any] = [
            "type": "user",
            "timestamp": timestamp,
            "message": ["role": "user", "content": text],
        ]
        if let branch { entry["gitBranch"] = branch }
        return line(entry)
    }

    private static let userLine = user("2026-06-11T12:00:00Z", text: "hello") + "\n"

    private static let usage: [String: Int] = [
        "input_tokens": 100, "output_tokens": 50,
        "cache_creation_input_tokens": 10, "cache_read_input_tokens": 200,
    ]

    /// A session log with every entry kind the parser handles, non-ASCII text
    /// in keys and values, out-of-order timestamps, lines that are not JSON,
    /// and blank lines.
    private static let fixture: String = {
        let lines: [String] = [
            line(["type": "summary", "summary": "Résumé — 総括"]),
            user("2026-06-11T12:00:00Z", text: "Build it, s'il vous plaît 🙏", branch: "main"),
            assistant("2026-06-11T12:00:05.250Z", model: "claude-sonnet-4-6", branch: "feature",
                      usage: usage, tools: [
                        toolUse("Bash", ["command": "swift build"]),
                        toolUse("Read", ["file_path": "/src/Ünïcode.swift"]),
                      ]),
            "this line is not JSON",
            "",
            user("2026-06-11T11:59:00Z", text: "earlier timestamp, later line"),
            assistant("2026-06-11T12:01:00Z", model: "claude-opus-4-6", usage: usage, tools: [
                toolUse("Write", ["file_path": "/src/new.swift", "content": "let x = \"🦊\"\n"]),
                toolUse("Edit", ["file_path": "/src/app.swift"]),
                toolUse("MultiEdit", ["edits": [["file_path": "/src/a.swift"], ["file_path": "/src/b.swift"]]]),
            ]),
            line(["type": "system", "timestamp": "2026-06-11T12:02:00Z", "content": "compacted"]),
            user("2026-06-11T12:03:00Z", text: "日本語でお願いします"),
            assistant("2026-06-11T12:04:00Z", model: "claude-sonnet-4-6", usage: usage, tools: [
                toolUse("Grep", ["pattern": "TODO", "path": "/src"]),
                toolUse("Glob", ["pattern": "**/*.swift"]),
            ]),
            user("2026-06-11T12:05:00Z", text: "now search"),
            assistant("2026-06-11T12:06:00Z", model: "claude-sonnet-4-6", usage: usage, tools: [
                toolUse("WebFetch", ["url": "https://example.com/日本"]),
                toolUse("WebSearch", ["query": "swift async stream"]),
            ]),
            "{\"type\": \"user\", \"timestamp\": \"broken",
            user("2026-06-11T12:10:00Z", text: "spawn helpers"),
            assistant("2026-06-11T12:11:00Z", model: "claude-sonnet-4-6", usage: usage, tools: [
                toolUse("Agent", ["description": "Explore codebase", "subagent_type": "Explore"]),
                toolUse("mcp__claude_ai_Gmail__search", ["query": "invoice"]),
            ]),
            user("2026-06-11T12:20:00Z", text: "last one", branch: "release"),
            assistant("2026-06-11T12:30:00.500Z", model: "claude-sonnet-4-6", usage: usage, tools: [
                toolUse("Bash", ["command": "echo 'naïve café 🦊' | wc -c"]),
            ]),
        ]
        return lines.joined(separator: "\n") + "\n"
    }()
}

/// Every field of an AISessionLog, in a form that can be compared.
private struct SessionSummary: Equatable {
    let id: String
    let projectPath: String
    let startedAt: Date?
    let endedAt: Date?
    let humanTurns: Int
    let assistantTurns: Int
    let tokens: [Int]
    let modelsUsed: Set<String>
    let toolsUsed: [String: Int]
    let filesTouched: [AIFileTouched]
    let bashCommands: [String]
    let gitBranch: String?
    let webFetches: [String]
    let webSearches: [String]
    let mcpCalls: [AIMCPCall]
    let subagentSpawns: [String]
    let searchOperations: [String]

    init(_ session: AISessionLog) {
        id = session.id
        projectPath = session.projectPath
        startedAt = session.startedAt
        endedAt = session.endedAt
        humanTurns = session.humanTurns
        assistantTurns = session.assistantTurns
        tokens = [session.tokens.input, session.tokens.output,
                  session.tokens.cacheCreation, session.tokens.cacheRead]
        modelsUsed = session.modelsUsed
        toolsUsed = session.toolsUsed
        filesTouched = session.filesTouched
        bashCommands = session.bashCommands
        gitBranch = session.gitBranch
        webFetches = session.webFetches
        webSearches = session.webSearches
        mcpCalls = session.mcpCalls
        subagentSpawns = session.subagentSpawns.map { "\($0.description)|\($0.agentType ?? "-")" }
        searchOperations = session.searchOperations.map { "\($0.type.rawValue)|\($0.pattern)" }
    }
}

private extension FileHandle {
    func appendAndClose(_ text: String) throws {
        defer { try? close() }
        try seekToEnd()
        try write(contentsOf: Data(text.utf8))
    }
}
