import Foundation

/// Reads commands from standard input on a background thread, one per line, and hands each to the
/// main queue (design section 2: nothing but the main thread touches a window or the log).
///
/// End of input ends the fixture: a test that dies cannot leave a window behind.
final class CommandReader {
    private let handler: ([String]) -> Void
    private let exitOnEOF: Bool

    init(exitOnEOF: Bool, handler: @escaping ([String]) -> Void) {
        self.exitOnEOF = exitOnEOF
        self.handler = handler
    }

    func start() {
        let handler = self.handler
        let exitOnEOF = self.exitOnEOF
        let thread = Thread {
            while let line = readLine(strippingNewline: true) {
                let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                guard !parts.isEmpty else { continue }
                DispatchQueue.main.async { handler(parts) }
            }
            if exitOnEOF {
                DispatchQueue.main.async { exit(0) }
            }
        }
        thread.name = "fixture-stdin"
        thread.start()
    }
}

/// One JSON object per line on standard output: the `ready` line and one reply per command.
enum Reply {
    static func send(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }
}
