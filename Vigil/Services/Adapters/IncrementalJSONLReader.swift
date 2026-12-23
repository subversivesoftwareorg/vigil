import Foundation
import os

/// Reads newline-delimited records (JSONL session logs) from append-only files
/// and remembers, per file, how far it has read and the state folded so far.
/// Reading the same file again only folds the bytes appended since.
///
/// The returned state is always what folding the whole file from byte zero
/// would produce:
/// - Only newline-terminated lines are saved. An unterminated last line (the
///   writer may be mid-append) is folded into the returned value but not into
///   the saved state, and the saved offset stays at its first byte, so the
///   next read sees that line again, complete or not.
/// - Lines are split on the newline byte before anything is decoded. That byte
///   never occurs inside a multi-byte UTF-8 sequence, so a character split
///   across two reads is put back together before it reaches the fold.
/// - Saved state is discarded, and the file read from zero, when the file is a
///   different file (device, inode or creation time changed), is shorter than
///   the saved offset, or no longer has the same bytes just before that offset
///   (rewritten in place).
///
/// Thread-safe. The lock is held only to look up or store an entry, never
/// while reading or folding; if two callers read the same file at once, both
/// get a correct result and the later store wins.
final class IncrementalJSONLReader<State: Sendable>: Sendable {

    typealias Fold = (inout State, Data) -> Void

    private struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    private struct Entry: Sendable {
        let identity: FileIdentity
        /// Byte offset just past the last newline folded into `state`.
        let offset: UInt64
        /// The bytes just before `offset` (at most `anchorLength`), compared
        /// against the file before reading on from `offset`.
        let anchor: [UInt8]
        /// State after folding every line before `offset`.
        let state: State
    }

    private static var newline: UInt8 { 0x0A }

    private let entries = OSAllocatedUnfairLock<[String: Entry]>(initialState: [:])
    private let chunkSize: Int
    private let anchorLength = 64

    /// - Parameter chunkSize: bytes requested per read. Lines longer than this
    ///   are assembled across reads; tests use tiny values to force splits.
    init(chunkSize: Int = 1 << 20) {
        precondition(chunkSize > 0)
        self.chunkSize = chunkSize
    }

    // MARK: - Reading

    /// Folds the lines of `path` into the state saved for it by an earlier
    /// read, or into `initial` if there is none (or it no longer applies),
    /// and returns the result. Empty lines are skipped. Returns nil if the
    /// file cannot be opened or read; a file that cannot be opened is
    /// forgotten.
    func read(path: String, initial: State, fold: Fold) -> State? {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            forget(path)
            return nil
        }
        defer { try? handle.close() }

        // Identity and size come from the open descriptor, so they describe
        // the file actually being read even if the path is swapped meanwhile.
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        let identity = FileIdentity(info)
        let size = UInt64(info.st_size)

        let saved = entries.withLock { $0[path] }

        var offset: UInt64 = 0
        var anchor: [UInt8] = []
        var state = initial
        if let saved, saved.identity == identity, saved.offset <= size,
           anchorMatches(saved, in: handle) {
            offset = saved.offset
            anchor = saved.anchor
            state = saved.state
        }

        var pending: [UInt8] = []
        do {
            try handle.seek(toOffset: offset)
            while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
                // `pending` holds no newline, so only the new bytes need searching.
                let searchFrom = pending.count
                pending.append(contentsOf: chunk)
                guard let lastNewline = pending[searchFrom...].lastIndex(of: Self.newline) else {
                    continue
                }

                var lineStart = 0
                while lineStart <= lastNewline,
                      let lineEnd = pending[lineStart...lastNewline].firstIndex(of: Self.newline) {
                    if lineEnd > lineStart {
                        fold(&state, Data(pending[lineStart..<lineEnd]))
                    }
                    lineStart = lineEnd + 1
                }

                let consumed = lastNewline + 1
                anchor = Array((anchor + pending[max(0, consumed - anchorLength)..<consumed])
                    .suffix(anchorLength))
                offset += UInt64(consumed)
                pending.removeFirst(consumed)
            }
        } catch {
            return nil
        }

        let entry = Entry(identity: identity, offset: offset, anchor: anchor, state: state)
        entries.withLock { $0[path] = entry }

        // The unterminated tail counts toward this result only; it is read
        // again next time from `offset`.
        if !pending.isEmpty {
            fold(&state, Data(pending))
        }
        return state
    }

    private func anchorMatches(_ entry: Entry, in handle: FileHandle) -> Bool {
        guard !entry.anchor.isEmpty else { return entry.offset == 0 }
        do {
            try handle.seek(toOffset: entry.offset - UInt64(entry.anchor.count))
            let bytes = try handle.read(upToCount: entry.anchor.count) ?? Data()
            return bytes.elementsEqual(entry.anchor)
        } catch {
            return false
        }
    }

    // MARK: - Saved State

    /// Drops the saved state for one file.
    func forget(_ path: String) {
        _ = entries.withLock { $0.removeValue(forKey: path) }
    }

    /// Drops the saved state for every file not in `paths`. Call after a scan
    /// that visited every file, so state for deleted files does not linger.
    func retainOnly(_ paths: Set<String>) {
        entries.withLock { entries in
            entries = entries.filter { paths.contains($0.key) }
        }
    }

    /// Paths with saved state.
    var trackedPaths: Set<String> {
        entries.withLock { Set($0.keys) }
    }

    /// Offset just past the last saved line of `path`, if any.
    func savedOffset(for path: String) -> UInt64? {
        entries.withLock { $0[path]?.offset }
    }
}
