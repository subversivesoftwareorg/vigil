import Foundation
import Testing
@testable import Vigil

@Suite("IncrementalJSONLReader")
struct IncrementalJSONLReaderTests {

    /// Collects each line handed to the fold, so tests can see exactly which
    /// lines were folded and how many fold calls a read made.
    private struct Lines: Sendable {
        var lines: [String] = []
    }

    private final class FoldCounter {
        var calls = 0
    }

    private func read(_ reader: IncrementalJSONLReader<Lines>, _ path: String,
                      counter: FoldCounter? = nil) -> [String]? {
        reader.read(path: path, initial: Lines()) { state, line in
            counter?.calls += 1
            state.lines.append(String(decoding: line, as: UTF8.self))
        }?.lines
    }

    // MARK: - Appending

    @Test("a re-read folds only the appended lines")
    func appendedLinesOnly() throws {
        let file = try TempFile("a\nb\n")
        let reader = IncrementalJSONLReader<Lines>()

        #expect(read(reader, file.path) == ["a", "b"])

        try file.append("c\nd\n")
        let counter = FoldCounter()
        #expect(read(reader, file.path, counter: counter) == ["a", "b", "c", "d"])
        #expect(counter.calls == 2)

        let idle = FoldCounter()
        #expect(read(reader, file.path, counter: idle) == ["a", "b", "c", "d"])
        #expect(idle.calls == 0)
    }

    @Test("empty lines are skipped")
    func emptyLines() throws {
        let file = try TempFile("\na\n\n\nb\n")
        #expect(read(IncrementalJSONLReader<Lines>(), file.path) == ["a", "b"])
    }

    // MARK: - Partial Trailing Line

    @Test("a trailing partial line is neither saved nor dropped")
    func partialTrailingLine() throws {
        let file = try TempFile("one\n{\"half\":")
        let reader = IncrementalJSONLReader<Lines>()

        // The tail is visible in this result, as a full parse would see it,
        // but the saved offset stays at its first byte.
        #expect(read(reader, file.path) == ["one", "{\"half\":"])
        #expect(reader.savedOffset(for: file.path) == 4)

        // Re-reading before the writer finishes changes nothing.
        #expect(read(reader, file.path) == ["one", "{\"half\":"])
        #expect(reader.savedOffset(for: file.path) == 4)

        // Once the line is finished it is folded exactly once, whole.
        try file.append(" 1}\ntwo\n")
        #expect(read(reader, file.path) == ["one", "{\"half\": 1}", "two"])
        #expect(reader.savedOffset(for: file.path) == UInt64(try file.size()))
    }

    @Test("an unterminated last line is counted on every read until it ends")
    func unterminatedLastLine() throws {
        let file = try TempFile("a\nlast")
        let reader = IncrementalJSONLReader<Lines>()
        #expect(read(reader, file.path) == ["a", "last"])
        #expect(read(reader, file.path) == ["a", "last"])
        try file.append("\n")
        #expect(read(reader, file.path) == ["a", "last"])
        #expect(reader.savedOffset(for: file.path) == 7)
    }

    // MARK: - UTF-8 Boundaries

    @Test("multi-byte characters split across reads decode intact",
          arguments: [1, 2, 3, 5, 7, 16])
    func multiByteAcrossChunks(chunkSize: Int) throws {
        let lines = ["é and ü", "日本語のテキスト", "fox 🦊 and flag 🇺🇦", "plain"]
        let file = try TempFile(lines.joined(separator: "\n") + "\n")
        let reader = IncrementalJSONLReader<Lines>(chunkSize: chunkSize)
        #expect(read(reader, file.path) == lines)
    }

    @Test("a character cut off by the writer is completed on the next read")
    func multiByteAcrossAppends() throws {
        let fox = Array("🦊".utf8)  // F0 9F A6 8A
        let file = try TempFile(Data("first\nsecond ".utf8) + Data(fox[0..<2]))
        let reader = IncrementalJSONLReader<Lines>()

        let partial = try #require(read(reader, file.path))
        #expect(partial.first == "first")
        #expect(reader.savedOffset(for: file.path) == 6)

        try file.append(Data(fox[2...]) + Data(" done\n".utf8))
        #expect(read(reader, file.path) == ["first", "second 🦊 done"])
    }

    // MARK: - Shrunk or Replaced Files

    @Test("a file shorter than the saved offset is re-read from zero")
    func truncatedFile() throws {
        let file = try TempFile("aaaa\nbbbb\ncccc\n")
        let reader = IncrementalJSONLReader<Lines>()
        _ = read(reader, file.path)

        try file.overwriteInPlace("x\n")
        #expect(read(reader, file.path) == ["x"])
    }

    @Test("a file replaced by a new inode is re-read from zero")
    func replacedInode() throws {
        let file = try TempFile("a\nb\n")
        let reader = IncrementalJSONLReader<Lines>()
        _ = read(reader, file.path)

        // Same leading bytes, so only the identity check can tell.
        try file.replaceViaRename("a\nb\nc\n")
        let counter = FoldCounter()
        #expect(read(reader, file.path, counter: counter) == ["a", "b", "c"])
        #expect(counter.calls == 3)
    }

    @Test("a changed creation date means a different file")
    func changedCreationDate() throws {
        let file = try TempFile("a\nb\n")
        let reader = IncrementalJSONLReader<Lines>()
        _ = read(reader, file.path)

        try FileManager.default.setAttributes(
            [.creationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        try file.append("c\n")
        let counter = FoldCounter()
        #expect(read(reader, file.path, counter: counter) == ["a", "b", "c"])
        #expect(counter.calls == 3)
    }

    @Test("a file rewritten in place to a longer length is re-read from zero")
    func rewrittenInPlace() throws {
        let file = try TempFile("a\nb\n")
        let reader = IncrementalJSONLReader<Lines>()
        _ = read(reader, file.path)
        let inode = try file.inode()

        // Same inode and creation date, longer than the saved offset: only
        // the bytes before the offset show that this is different content.
        try file.overwriteInPlace("new content\nmore\n")
        #expect(try file.inode() == inode)
        #expect(read(reader, file.path) == ["new content", "more"])
    }

    // MARK: - Deleted Files

    @Test("reading a missing file returns nil and forgets it")
    func missingFile() throws {
        let file = try TempFile("a\n")
        let reader = IncrementalJSONLReader<Lines>()
        _ = read(reader, file.path)
        #expect(reader.trackedPaths == [file.path])

        try FileManager.default.removeItem(atPath: file.path)
        #expect(read(reader, file.path) == nil)
        #expect(reader.trackedPaths.isEmpty)
    }

    @Test("retainOnly drops state for files not in the set")
    func retainOnly() throws {
        let kept = try TempFile("a\n")
        let dropped = try TempFile("b\n")
        let reader = IncrementalJSONLReader<Lines>()
        _ = read(reader, kept.path)
        _ = read(reader, dropped.path)
        #expect(reader.trackedPaths == [kept.path, dropped.path])

        reader.retainOnly([kept.path])
        #expect(reader.trackedPaths == [kept.path])
    }
}

// MARK: - Temp File Helper

/// A file in a fresh temp directory, removed when the value is deallocated.
final class TempFile {
    let directory: URL
    let path: String

    convenience init(_ contents: String, name: String = "session.jsonl") throws {
        try self.init(Data(contents.utf8), name: name)
    }

    init(_ contents: Data, name: String = "session.jsonl") throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent(name).path
        try contents.write(to: URL(fileURLWithPath: path))
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func append(_ text: String) throws {
        try append(Data(text.utf8))
    }

    func append(_ data: Data) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    /// Truncates and rewrites the same inode.
    func overwriteInPlace(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// Writes a new file beside this one and renames it over this path.
    func replaceViaRename(_ text: String) throws {
        let staging = directory.appendingPathComponent("staging-\(UUID().uuidString)")
        try Data(text.utf8).write(to: staging)
        guard rename(staging.path, path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func size() throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.size] as? NSNumber)?.intValue ?? -1
    }

    func inode() throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    }
}
