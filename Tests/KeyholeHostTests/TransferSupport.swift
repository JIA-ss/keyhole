import Compression
import XCTest
import KeyholeCore
@testable import KeyholeHost

/// An in-memory pasteboard for the watcher tests. No test touches the general pasteboard.
final class FakePasteboard: PasteboardAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[PasteboardEntry]] = []
    private var count = 10
    private(set) var dataReads = 0
    /// Every data read sleeps this long (the watchdog test).
    var readDelay: TimeInterval = 0

    var changeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    /// Another application writes.
    func set(_ items: [[PasteboardEntry]]) {
        lock.lock()
        self.items = items
        count += 1
        lock.unlock()
    }

    func setText(_ text: String, extra: [PasteboardEntry] = []) {
        set([[PasteboardEntry(PasteboardTypes.utf8Text, Data(text.utf8))] + extra])
    }

    func setFiles(_ paths: [String]) {
        set(paths.map { [PasteboardEntry(PasteboardTypes.fileURL, Data(URL(fileURLWithPath: $0).absoluteString.utf8))] })
    }

    var current: [[PasteboardEntry]] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func types() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        var seen: [String] = []
        for entry in items.flatMap({ $0 }) where !seen.contains(entry.type) { seen.append(entry.type) }
        return seen
    }

    func itemTypes() -> [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return items.map { $0.map(\.type) }
    }

    func data(item: Int, type: String) -> Data? {
        if readDelay > 0 { Thread.sleep(forTimeInterval: readDelay) }
        lock.lock()
        defer { lock.unlock() }
        dataReads += 1
        guard items.indices.contains(item) else { return nil }
        return items[item].first { $0.type == type }?.data
    }

    func data(type: String) -> Data? {
        if readDelay > 0 { Thread.sleep(forTimeInterval: readDelay) }
        lock.lock()
        defer { lock.unlock() }
        dataReads += 1
        return items.flatMap { $0 }.first { $0.type == type }?.data
    }

    func write(_ items: [[PasteboardEntry]], currentHostOnly: Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        self.items = items
        count += 1
        return count
    }

    func clear() -> Int {
        lock.lock()
        defer { lock.unlock() }
        items = []
        count += 1
        return count
    }

    func release() {}
}

/// A log sink for the "no name, path, id or token in any line" rule (T9, T11.1).
final class LeakSink: LogSink, @unchecked Sendable {
    private let storage = Locked<[String]>([])
    private let needles = Locked<[String]>([])

    func write(_ line: String) { storage.withLock { $0.append(line) } }
    var lines: [String] { storage.value }

    /// Text that must never appear in a line: a file name, a path, an upload id, a token.
    func forbid(_ text: String) {
        guard !text.isEmpty else { return }
        needles.withLock { $0.append(text) }
    }

    func verify(file: StaticString = #filePath, line: UInt = #line) {
        let needles = needles.value
        for entry in lines {
            for needle in needles where entry.contains(needle) {
                XCTFail("a log line holds transfer content (\(needle.count) characters matched)", file: file, line: line)
            }
            // Shapes that need no known value: a 43-character token or a 22-character id as a value.
            for value in entry.split(whereSeparator: { "\" ,:{}[]=".contains($0) }) {
                let text = String(value)
                if TransferName.isToken(text) || (TransferName.isUploadId(text) && !text.allSatisfy(\.isLetter)) {
                    XCTFail("a log line holds something shaped like a token or an upload id", file: file, line: line)
                }
            }
        }
    }
}

enum TransferFixtures {
    /// A 2 x 2 PNG.
    static let png: Data = TestHooks.clipImage() ?? Data()

    /// A unique pasteboard name; the pasteboard is released when the test ends.
    static func pasteboard(_ test: XCTestCase) -> SystemPasteboard {
        let board = SystemPasteboard(name: "dev.keyhole.test." + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
        test.addTeardownBlock { board.release() }
        return board
    }

    /// A private directory (0700) that is removed when the test ends; its real path.
    static func directory(_ test: XCTestCase) -> String {
        let path = Fixtures.temporaryDirectory(test)
        XCTAssertEqual(mkdir(path, 0o700), 0)
        return ClipFileOpener.realPath(path)
    }

    @discardableResult
    static func file(_ path: String, _ content: Data = Data("content\n".utf8)) -> String {
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: content))
        return path
    }

    static func mode(_ path: String) -> mode_t {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        return st.st_mode & 0o777
    }

    static func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// A valid, fully transparent RGBA PNG of the given size whose file stays small however large
    /// the bitmap is (a "decompression bomb" when the size is large). The zlib stream is compressed
    /// from one reused buffer, so the test never holds the bitmap.
    static func blankPNG(width: Int, height: Int) -> Data {
        func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        func crc32(_ bytes: [UInt8]) -> UInt32 {
            var c: UInt32 = 0xFFFF_FFFF
            for b in bytes {
                c ^= UInt32(b)
                for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 }
            }
            return ~c
        }
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let t = Array(type.utf8)
            return be(UInt32(body.count)) + t + body + be(crc32(t + body))
        }
        // Every row is filter byte 0 and 4 zero bytes per pixel: the raw stream is all zeros.
        let raw = height * (1 + 4 * width)
        var deflate: [UInt8] = []
        let zeros = [UInt8](repeating: 0, count: 1 << 20)
        var out = [UInt8](repeating: 0, count: 1 << 16)
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return Data() }
        defer { compression_stream_destroy(stream) }
        var left = raw
        zeros.withUnsafeBufferPointer { input in
            out.withUnsafeMutableBufferPointer { output in
                var status = COMPRESSION_STATUS_OK
                repeat {
                    if stream.pointee.src_size == 0 && left > 0 {
                        let n = min(left, input.count)
                        stream.pointee.src_ptr = input.baseAddress!
                        stream.pointee.src_size = n
                        left -= n
                    }
                    stream.pointee.dst_ptr = output.baseAddress!
                    stream.pointee.dst_size = output.count
                    status = compression_stream_process(stream, left == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    deflate.append(contentsOf: output.prefix(output.count - stream.pointee.dst_size))
                } while status == COMPRESSION_STATUS_OK
            }
        }
        // `COMPRESSION_ZLIB` is raw DEFLATE: add the zlib header and the Adler-32 of `raw` zeros.
        let adler = (UInt32(raw % 65521) << 16) | 1
        var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        png += chunk("IHDR", be(UInt32(width)) + be(UInt32(height)) + [8, 6, 0, 0, 0])
        png += chunk("IDAT", [0x78, 0x01] + deflate + be(adler))
        png += chunk("IEND", [])
        return Data(png)
    }
}
