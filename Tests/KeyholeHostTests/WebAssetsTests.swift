import XCTest
import CoreGraphics
import ImageIO
import KeyholeCore
@testable import KeyholeHost

final class WebAssetsTests: XCTestCase {
    /// `<repository>/Web`, found from this file's own path.
    static var webDirectory: String {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("Web").path
    }

    /// The generated table is exactly the content of `Web/`. When this fails, run
    /// `scripts/gen-web-assets.sh`.
    func testEmbeddedAssetsMatchWebDirectory() throws {
        let directory = WebAssetsTests.webDirectory
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: directory).filter { !$0.hasPrefix(".") }.sorted()
        let assets = WebAssets()
        XCTAssertEqual(assets.names, onDisk, "run scripts/gen-web-assets.sh")
        XCTAssertEqual(GeneratedWebAssets.files.map(\.name), onDisk, "the table is sorted by name")
        for name in onDisk {
            let expected = FileManager.default.contents(atPath: directory + "/" + name)
            XCTAssertEqual(assets.file(name)?.data, expected, "\(name) is out of date: run scripts/gen-web-assets.sh")
        }
    }

    func testThePagesTheServerNeedsAreThere() {
        let assets = WebAssets()
        XCTAssertNotNil(assets.appPage())
        XCTAssertNotNil(assets.loginPage([]))
        XCTAssertTrue(assets.missingFiles().isEmpty)
        for name in ["app.js", "proto.js", "video.js", "layout.js", "input.js", "keymap.js", "winkeys.js", "ui.js",
                     "transfer.js", "audio.js", "app.css", "login.css"] {
            XCTAssertNotNil(assets.file(name), name)
        }
    }

    func testLoginVariantsAreClassTokensOnTheBodyTag() throws {
        let assets = WebAssets()
        let plain = String(decoding: try XCTUnwrap(assets.loginPage([])), as: UTF8.self)
        XCTAssertEqual(plain.components(separatedBy: WebAssets.loginBodyTag).count, 2, "exactly one body tag to replace")

        let all = String(decoding: try XCTUnwrap(assets.loginPage([.cleartext, .wrong, .limited, .noLAN])), as: UTF8.self)
        XCTAssertTrue(all.contains(#"<body class="login s-cleartext s-wrong s-limited s-no-lan">"#))
        XCTAssertEqual(all.count, plain.count + " s-cleartext s-wrong s-limited s-no-lan".count, "nothing else changed")

        let wrong = String(decoding: try XCTUnwrap(assets.loginPage(.wrong)), as: UTF8.self)
        XCTAssertTrue(wrong.contains(#"<body class="login s-wrong">"#))
        // The sign-in page works without script.
        XCTAssertFalse(plain.contains("<script"))
        XCTAssertTrue(plain.contains(#"method="post""#) || plain.contains(#"method="POST""#))
    }

    func testStaticLookupIsAnExactMatchOnKnownNames() {
        let assets = WebAssets()
        XCTAssertEqual(assets.staticAsset(path: "/app.js")?.contentType, "text/javascript; charset=utf-8")
        XCTAssertEqual(assets.staticAsset(path: "/favicon.svg")?.contentType, "image/svg+xml")
        for path in ["/", "", "app.js", "/index.html", "/login.html", "/App.js", "/app.js?x", "/./app.js", "/../Web/app.js",
                     "//app.js", "/app.js/", "/%61pp.js"] {
            XCTAssertNil(assets.staticAsset(path: path), path)
        }
    }

    func testWebRootReadsTheSameNamesFromDisk() throws {
        let root = Fixtures.temporaryDirectory(self)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let assets = WebAssets(webRoot: root)
        XCTAssertTrue(assets.usesWebRoot)
        XCTAssertEqual(assets.missingFiles(), assets.names, "an empty directory misses everything")

        try Data("console.log('override')".utf8).write(to: URL(fileURLWithPath: root + "/app.js"))
        try Data("secret".utf8).write(to: URL(fileURLWithPath: root + "/notes.txt"))
        XCTAssertEqual(assets.staticAsset(path: "/app.js")?.data, Data("console.log('override')".utf8))
        XCTAssertNil(assets.staticAsset(path: "/notes.txt"), "only names of the embedded table are served")
        XCTAssertFalse(assets.missingFiles().contains("app.js"))

        // The real Web directory is a complete web root.
        XCTAssertTrue(WebAssets(webRoot: WebAssetsTests.webDirectory).missingFiles().isEmpty)
    }
}

final class TestPatternTests: XCTestCase {
    /// Decodes a JPEG and returns the RGB value at a pixel (origin top left).
    static func pixels(_ jpeg: Data) throws -> (width: Int, height: Int, at: (Int, Int) -> (Int, Int, Int)) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let width = image.width, height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &buffer, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let copy = buffer
        return (width, height, { x, y in
            let i = (y * width + x) * 4
            return (Int(copy[i]), Int(copy[i + 1]), Int(copy[i + 2]))
        })
    }

    static func assertColor(_ actual: (Int, Int, Int), _ expected: (UInt8, UInt8, UInt8), tolerance: Int = 12,
                            _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let ok = abs(actual.0 - Int(expected.0)) <= tolerance && abs(actual.1 - Int(expected.1)) <= tolerance
            && abs(actual.2 - Int(expected.2)) <= tolerance
        XCTAssertTrue(ok, "\(message): got \(actual), expected \(expected)", file: file, line: line)
    }

    func testTheRenderedFrameIsACompleteJPEGOfTheStatedSize() throws {
        let jpeg = try XCTUnwrap(TestPatternSource.render(index: 0))
        let bytes = [UInt8](jpeg)
        XCTAssertEqual(Array(bytes.prefix(2)), [0xFF, 0xD8], "SOI")
        XCTAssertEqual(Array(bytes.suffix(2)), [0xFF, 0xD9], "EOI")
        let decoded = try TestPatternTests.pixels(jpeg)
        XCTAssertEqual(decoded.width, TestPatternSource.width)
        XCTAssertEqual(decoded.height, TestPatternSource.height)
    }

    func testTheQuadrantsAndTheMovingBlockHaveTheStatedColours() throws {
        let decoded = try TestPatternTests.pixels(try XCTUnwrap(TestPatternSource.render(index: 3)))
        TestPatternTests.assertColor(decoded.at(160, 96), TestPatternSource.red, "top left")
        TestPatternTests.assertColor(decoded.at(480, 96), TestPatternSource.green, "top right")
        TestPatternTests.assertColor(decoded.at(160, 288), TestPatternSource.blue, "bottom left")
        TestPatternTests.assertColor(decoded.at(480, 288), TestPatternSource.white, "bottom right")
        let stripY = TestPatternSource.height - TestPatternSource.stripHeight / 2
        let blockX = TestPatternSource.blockX(index: 3)
        XCTAssertEqual(blockX, 24)
        TestPatternTests.assertColor(decoded.at(blockX + TestPatternSource.blockWidth / 2, stripY), TestPatternSource.block,
                                     tolerance: 24, "block")
        TestPatternTests.assertColor(decoded.at(600, stripY), TestPatternSource.strip, tolerance: 24, "strip")
        // The block wraps inside the picture.
        XCTAssertLessThanOrEqual(TestPatternSource.blockX(index: 100_000) + TestPatternSource.blockWidth, TestPatternSource.width)
    }

    final class Collector: FrameSourceDelegate {
        let frames = Locked<[EncodedFrame]>([])
        let statuses = Locked<[CaptureState]>([])
        let enough = DispatchSemaphore(value: 0)
        func frameSource(_ source: FrameSource, didProduce frame: EncodedFrame) {
            let count = frames.withLock { frames -> Int in
                frames.append(frame)
                return frames.count
            }
            if count == 3 { enough.signal() }
        }
        func frameSourceStatusDidChange(_ source: FrameSource) {
            statuses.withLock { $0.append(source.status.capture) }
        }
    }

    func testTheSourceProducesFramesOnlyWhileSomeoneWatches() throws {
        let source = TestPatternSource(clock: SystemClock(), fps: 30)
        let collector = Collector()
        source.start(delegate: collector)
        XCTAssertEqual(source.codecs, [.jpeg])
        XCTAssertEqual(source.status.capture, .paused)

        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertTrue(collector.frames.value.isEmpty, "idle demand produces nothing")

        var demand = FrameDemand(fps: 30, kbps: nil, scale: .auto)
        demand.jpegClients = 1
        source.update(demand: demand)
        XCTAssertEqual(collector.enough.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(source.status.capture, .running)
        let frame = try XCTUnwrap(collector.frames.value.first)
        XCTAssertEqual(frame.format, .jpeg(width: 640, height: 400))
        XCTAssertTrue(frame.flags.contains(.key))
        XCTAssertEqual(frame.geometry.id, 1)
        XCTAssertEqual(frame.geometry.stageSize, CGSize(width: 640, height: 400))

        source.update(demand: FrameDemand(fps: 30, kbps: nil, scale: .auto))
        Thread.sleep(forTimeInterval: 0.1)
        let count = collector.frames.value.count
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(collector.frames.value.count, count, "stopped with the last viewer")
        XCTAssertEqual(source.status.capture, .paused)
        XCTAssertEqual(collector.statuses.value, [.running, .paused])
        source.stop()
    }
}
