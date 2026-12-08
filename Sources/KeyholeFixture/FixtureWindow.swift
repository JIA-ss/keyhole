import AppKit
import ApplicationServices

/// Colours and layout of the fixture's main window. Everything is in points relative to the top-left
/// corner of the window content, so a test can compute where each colour must appear in the stream.
///
/// ```
/// +M-------------------+-------------------M+   M: 16 pt corner markers
/// |        red         |       green        |
/// |               +---------+               |   patch: 64 pt square at the centre of the field
/// +---------------|  patch  |---------------+
/// |               +---------+               |
/// |        blue        |       yellow       |
/// +--------------------+--------------------+
/// | counter strip, 24 pt, with a moving block                                              |
/// +----------------------------------------------------------------------------------------+
/// | controls, 120 pt: button, text field, secure field, popup button, scrolling text view  |
/// +M---------------------------------------------------------------------------------------M+
/// ```
enum FixtureLayout {
    static let controlsHeight: CGFloat = 120
    static let stripHeight: CGFloat = 24
    static let marker: CGFloat = 16
    static let patch: CGFloat = 64
    static let blockWidth: CGFloat = 32
    /// Edge of one cell of the detail pattern, points.
    static let detailCell: CGFloat = 4

    /// The colour of one cell of the detail pattern at a tick (tests repeat this formula). Every
    /// channel moves its own way from tick to tick, so no motion vector predicts the next picture.
    static func detailColor(column: Int, row: Int, tick: Int) -> RGB {
        ((column * 53 + row * 97 + tick * 61) & 255, (column * 151 + row * 29 + 85 + tick * 113) & 255,
         (column * 211 + row * 173 + 170 + tick * 197) & 255)
    }
    static let blockStep: CGFloat = 8

    typealias RGB = (r: Int, g: Int, b: Int)
    static let red: RGB = (255, 0, 0)
    static let green: RGB = (0, 255, 0)
    static let blue: RGB = (0, 0, 255)
    static let yellow: RGB = (255, 255, 0)
    static let white: RGB = (255, 255, 255)
    static let strip: RGB = (32, 32, 32)
    static let block: RGB = (255, 255, 0)
    static let controls: RGB = (208, 208, 208)
    static let markerTopLeft: RGB = (255, 0, 255)
    static let markerTopRight: RGB = (0, 255, 255)
    static let markerBottomLeft: RGB = (255, 128, 0)
    static let markerBottomRight: RGB = (0, 0, 0)
    static let second: RGB = (128, 0, 255)
    static let popup: RGB = (255, 128, 0)
    static let overlay: RGB = (0, 128, 128)
    static let occluder: RGB = (0, 255, 255)

    static func color(_ c: RGB) -> NSColor {
        NSColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
    }

    static func fieldHeight(_ size: CGSize) -> CGFloat {
        max(0, size.height - controlsHeight - stripHeight)
    }

    /// Named rectangles of a window of `size` with the colour each must show, for tests.
    static func regions(size: CGSize, patch: RGB, blockX: CGFloat = 0) -> [String: [Double]] {
        let w = size.width, field = fieldHeight(size), m = marker
        func entry(_ rect: CGRect, _ c: RGB) -> [Double] {
            [Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height), Double(c.r), Double(c.g), Double(c.b)]
        }
        let half = CGSize(width: w / 2, height: field / 2)
        // The quadrant rectangles leave out the markers and the patch, so every point inside one
        // shows the quadrant colour.
        return [
            "red": entry(CGRect(x: m, y: m, width: half.width - m - FixtureLayout.patch / 2, height: half.height - m - FixtureLayout.patch / 2), red),
            "green": entry(CGRect(x: half.width + FixtureLayout.patch / 2, y: m, width: half.width - m - FixtureLayout.patch / 2,
                                  height: half.height - m - FixtureLayout.patch / 2), green),
            "blue": entry(CGRect(x: 0, y: half.height + FixtureLayout.patch / 2, width: half.width - FixtureLayout.patch / 2,
                                 height: half.height - FixtureLayout.patch / 2), blue),
            "yellow": entry(CGRect(x: half.width + FixtureLayout.patch / 2, y: half.height + FixtureLayout.patch / 2,
                                   width: half.width - FixtureLayout.patch / 2, height: half.height - FixtureLayout.patch / 2), yellow),
            "patch": entry(CGRect(x: (w - FixtureLayout.patch) / 2, y: (field - FixtureLayout.patch) / 2,
                                  width: FixtureLayout.patch, height: FixtureLayout.patch), patch),
            "markerTopLeft": entry(CGRect(x: 0, y: 0, width: m, height: m), markerTopLeft),
            "markerTopRight": entry(CGRect(x: w - m, y: 0, width: m, height: m), markerTopRight),
            "markerBottomLeft": entry(CGRect(x: 0, y: size.height - m, width: m, height: m), markerBottomLeft),
            "markerBottomRight": entry(CGRect(x: w - m, y: size.height - m, width: m, height: m), markerBottomRight),
            // The wider part of the strip beside the moving block.
            "strip": entry(blockX + blockWidth / 2 < w / 2
                               ? CGRect(x: blockX + blockWidth, y: field, width: w - blockX - blockWidth, height: stripHeight)
                               : CGRect(x: 0, y: field, width: blockX, height: stripHeight), strip),
            "block": entry(CGRect(x: blockX, y: field, width: min(blockWidth, w - blockX), height: stripHeight), block),
        ]
    }
}

/// The picture of the main window: quadrants, markers, patch, counter strip, control background.
final class FixtureCanvasView: NSView {
    var tick = 0 { didSet { needsDisplay = true } }
    var patchColor: FixtureLayout.RGB = FixtureLayout.white { didSet { needsDisplay = true } }
    /// Heavy animation: the vertical split between the quadrants sweeps left and right, so most of
    /// the picture changes with every tick.
    var heavy = false { didSet { needsDisplay = true } }
    /// Detail: the field is filled with small cells of many colours, so a low bitrate shows; the
    /// colour of every cell is a formula a test can repeat.
    var detail = Detail.off { didSet { needsDisplay = true } }

    enum Detail: String {
        case off
        /// The pattern slides one cell to the left per tick: a translation, cheap for a video encoder.
        case shift
        /// Every cell changes its colour its own way with every tick: nothing predicts the next picture.
        case noise
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    /// The left edge of the moving block in the counter strip.
    var blockX: CGFloat {
        let span = max(1, bounds.width - FixtureLayout.blockWidth)
        return (CGFloat(tick) * FixtureLayout.blockStep).truncatingRemainder(dividingBy: span)
    }

    override func draw(_ dirtyRect: NSRect) {
        let size = bounds.size
        let field = FixtureLayout.fieldHeight(size)
        var splitX = size.width / 2
        if heavy { splitX += CGFloat(sin(Double(tick) / 6)) * size.width * 0.3 }
        let halfH = field / 2
        func fill(_ c: FixtureLayout.RGB, _ rect: CGRect) {
            FixtureLayout.color(c).setFill()
            rect.fill()
        }
        fill(FixtureLayout.red, CGRect(x: 0, y: 0, width: splitX, height: halfH))
        fill(FixtureLayout.green, CGRect(x: splitX, y: 0, width: size.width - splitX, height: halfH))
        fill(FixtureLayout.blue, CGRect(x: 0, y: halfH, width: splitX, height: field - halfH))
        fill(FixtureLayout.yellow, CGRect(x: splitX, y: halfH, width: size.width - splitX, height: field - halfH))
        if detail != .off {
            let cell = FixtureLayout.detailCell
            let shift = detail == .shift ? tick : 0, time = detail == .noise ? tick : 0
            let columns = Int((size.width / cell).rounded(.up)), rows = Int((field / cell).rounded(.up))
            for row in 0..<rows {
                for column in 0..<columns {
                    fill(FixtureLayout.detailColor(column: column + shift, row: row, tick: time),
                         CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: min(cell, field - CGFloat(row) * cell)))
                }
            }
        }
        fill(patchColor, CGRect(x: (size.width - FixtureLayout.patch) / 2, y: (field - FixtureLayout.patch) / 2,
                                width: FixtureLayout.patch, height: FixtureLayout.patch))
        fill(FixtureLayout.strip, CGRect(x: 0, y: field, width: size.width, height: FixtureLayout.stripHeight))
        fill(FixtureLayout.block, CGRect(x: blockX, y: field, width: FixtureLayout.blockWidth, height: FixtureLayout.stripHeight))
        fill(FixtureLayout.controls, CGRect(x: 0, y: field + FixtureLayout.stripHeight, width: size.width,
                                            height: size.height - field - FixtureLayout.stripHeight))
        let m = FixtureLayout.marker
        fill(FixtureLayout.markerTopLeft, CGRect(x: 0, y: 0, width: m, height: m))
        fill(FixtureLayout.markerTopRight, CGRect(x: size.width - m, y: 0, width: m, height: m))
        fill(FixtureLayout.markerBottomLeft, CGRect(x: 0, y: size.height - m, width: m, height: m))
        fill(FixtureLayout.markerBottomRight, CGRect(x: size.width - m, y: size.height - m, width: m, height: m))
    }
}

/// A view of one flat colour (second window, popup, overlay, occluder).
final class SolidView: NSView {
    var color: FixtureLayout.RGB { didSet { needsDisplay = true } }
    /// Occluder animation: every tick alternates between the colour and a slightly darker shade.
    var tick = 0 { didSet { needsDisplay = true } }
    var animating = false

    init(color: FixtureLayout.RGB) {
        self.color = color
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        var c = color
        if animating, tick % 2 == 1 { c = (max(0, c.r - 24), max(0, c.g - 24), max(0, c.b - 24)) }
        FixtureLayout.color(c).setFill()
        bounds.fill()
    }
}

/// A borderless window that can still become key, so that the controls accept keyboard input.
final class FixtureNSWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct FixtureOptions {
    enum Role: String { case main, occluder }

    var role = Role.main
    /// Global points, origin at the top-left of the main display.
    var frame = CGRect(x: 200, y: 120, width: 640, height: 480)
    var logPath: String?
    var titled = false
    var regular = false
    var floating: Bool?
    var color: FixtureLayout.RGB?
    var lifetime: TimeInterval = 900
    var readStdin = true
    var pasteboard: String?
    var clip = FixtureClipboard.Mode.none

    static let usage = """
        usage: KeyholeFixture [--role main|occluder] [--frame x,y,w,h] [--log <path>] [--titled] [--regular]
                              [--floating] [--color r,g,b] [--lifetime <seconds>] [--no-stdin]
                              [--pasteboard <name>] [--clip text|image|file|files|concealed|unreadable|none]
        Commands arrive on standard input, one per line; every command is answered with one JSON line.
        """

    static func parse(_ arguments: [String]) -> FixtureOptions? {
        var options = FixtureOptions()
        var args = Array(arguments.dropFirst())
        func numbers(_ text: String, _ count: Int) -> [Double]? {
            let values = text.split(separator: ",").compactMap { Double($0) }
            return values.count == count ? values : nil
        }
        while !args.isEmpty {
            let arg = args.removeFirst()
            switch arg {
            case "--role":
                guard !args.isEmpty, let role = Role(rawValue: args.removeFirst()) else { return nil }
                options.role = role
            case "--frame":
                guard !args.isEmpty, let v = numbers(args.removeFirst(), 4), v[2] >= 64, v[3] >= 64 else { return nil }
                options.frame = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
            case "--log":
                guard !args.isEmpty else { return nil }
                options.logPath = args.removeFirst()
            case "--titled": options.titled = true
            case "--regular": options.regular = true
            case "--floating": options.floating = true
            case "--color":
                guard !args.isEmpty, let v = numbers(args.removeFirst(), 3) else { return nil }
                options.color = (Int(v[0]), Int(v[1]), Int(v[2]))
            case "--lifetime":
                guard !args.isEmpty, let v = Double(args.removeFirst()), v > 0 else { return nil }
                options.lifetime = v
            case "--no-stdin": options.readStdin = false
            case "--pasteboard":
                guard !args.isEmpty else { return nil }
                let name = args.removeFirst()
                guard !name.isEmpty else { return nil }
                options.pasteboard = name
            case "--clip":
                guard !args.isEmpty, let mode = FixtureClipboard.Mode(rawValue: args.removeFirst()) else { return nil }
                options.clip = mode
            default: return nil
            }
        }
        return options
    }
}

/// Owns the fixture's windows and executes commands. Main thread only.
final class FixtureController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    let options: FixtureOptions
    let log: EventLog

    private var window: NSWindow!
    private var canvas: FixtureCanvasView?
    private var solid: SolidView?
    private var second: NSWindow?
    private var popup: NSWindow?
    private var overlay: NSWindow?
    private var panel: NSOpenPanel?
    private var animTimer: Timer?
    private var eventMonitor: Any?
    private var reader: CommandReader?
    private var activity: NSObjectProtocol?

    private var button: NSButton?
    private var copyButton: NSButton?
    private lazy var clipboard = FixtureClipboard(name: options.pasteboard, mode: options.clip)
    private var textField: NSTextField?
    private var secureField: NSSecureTextField?
    private var popUpButton: NSPopUpButton?
    private var textView: NSTextView?
    private var scrollView: NSScrollView?
    private var clickLabel: NSTextField?
    private var buttonClicks = 0
    private var commandCount = 0

    init(options: FixtureOptions) {
        self.options = options
        self.log = EventLog(path: options.logPath)
    }

    // MARK: Coordinates

    /// Height of the primary screen: AppKit's origin is its bottom-left corner, CoreGraphics' its
    /// top-left one.
    private var primaryHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    private func appKitRect(_ cg: CGRect) -> NSRect {
        NSRect(x: cg.minX, y: primaryHeight - cg.minY - cg.height, width: cg.width, height: cg.height)
    }

    private func cgRect(_ appKit: NSRect) -> CGRect {
        CGRect(x: appKit.minX, y: primaryHeight - appKit.minY - appKit.height, width: appKit.width, height: appKit.height)
    }

    private func list(_ rect: CGRect) -> [Double] {
        [Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height)]
    }

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The fixture must keep drawing while it is covered or in the background.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                         reason: "test fixture animation")
        buildMenu()
        switch options.role {
        case .main: buildMainWindow()
        case .occluder: buildOccluder()
        }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
            self?.log.record(event)
            return event
        }
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.log.write("appActive")
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.log.write("appInactive")
        }
        Timer.scheduledTimer(withTimeInterval: options.lifetime, repeats: false) { _ in exit(0) }
        if options.readStdin {
            let reader = CommandReader(exitOnEOF: true) { [weak self] parts in self?.run(parts) }
            reader.start()
            self.reader = reader
        }
        log.write("ready", ["role": options.role.rawValue])
        if options.role == .main {
            log.write("clipImage", ["sha256": FixtureClipboard.sha256(clipboard.image), "bytes": clipboard.image.count])
            if let frame = controlFrame(copyButton) { log.write("clipButton", ["frame": frame]) }
        }
        var ready = state()
        ready["ready"] = true
        Reply.send(ready)
    }

    private func buildMenu() {
        let main = NSMenu()
        let item = NSMenuItem()
        main.addItem(item)
        let menu = NSMenu(title: "Fixture")
        let ping = NSMenuItem(title: "Ping", action: #selector(menuPing(_:)), keyEquivalent: "p")
        ping.keyEquivalentModifierMask = [.command, .shift]
        ping.target = self
        menu.addItem(ping)
        // Custom selectors, so that the text view's own copy and paste never run for these keys.
        let copy = NSMenuItem(title: "Copy", action: #selector(menuCopy(_:)), keyEquivalent: "c")
        copy.target = self
        menu.addItem(copy)
        let paste = NSMenuItem(title: "Paste", action: #selector(menuPaste(_:)), keyEquivalent: "v")
        paste.target = self
        menu.addItem(paste)
        item.submenu = menu
        NSApp.mainMenu = main
    }

    @objc private func menuPing(_ sender: Any?) {
        log.write("menuItem", ["title": "Ping"])
    }

    /// "Copy": writes the content of the current mode (the menu item and the button).
    @objc private func menuCopy(_ sender: Any?) {
        var fields: [String: Any] = ["mode": clipboard.mode.rawValue, "wrote": false,
                                     "changeCount": clipboard.pasteboard.changeCount]
        if let count = clipboard.write() {
            fields["wrote"] = true
            fields["changeCount"] = count
        }
        log.write("clipWrite", fields)
    }

    /// "Paste": reports what the pasteboard holds and inserts nothing anywhere.
    @objc private func menuPaste(_ sender: Any?) {
        log.write("paste", clipboard.describe())
    }

    private func makeWindow(frame: CGRect, titled: Bool) -> NSWindow {
        let style: NSWindow.StyleMask = titled ? [.titled, .miniaturizable, .resizable] : [.borderless, .miniaturizable]
        let w = FixtureNSWindow(contentRect: appKitRect(frame), styleMask: style, backing: .buffered, defer: false)
        w.isOpaque = true
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        // No opening animation: while it runs the window server reports bounds a point larger.
        w.animationBehavior = .none
        w.title = "KeyholeFixture"
        w.delegate = self
        return w
    }

    private func buildMainWindow() {
        window = makeWindow(frame: options.frame, titled: options.titled)
        let canvas = FixtureCanvasView(frame: NSRect(origin: .zero, size: options.frame.size))
        canvas.autoresizingMask = [.width, .height]
        window.contentView = canvas
        self.canvas = canvas
        buildControls(in: canvas)
        if options.floating == true { window.level = .floating }
        window.orderFrontRegardless()
    }

    private func buildOccluder() {
        window = makeWindow(frame: options.frame, titled: false)
        let view = SolidView(color: options.color ?? FixtureLayout.occluder)
        window.contentView = view
        solid = view
        window.level = options.floating == false ? .normal : .floating
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
    }

    /// Real AppKit controls in the bottom strip, for the input tests. All of them are pinned to the
    /// bottom-left corner so that resizing the window does not move them.
    private func buildControls(in canvas: FixtureCanvasView) {
        // The canvas is flipped: y grows downwards.
        let top = canvas.bounds.height - FixtureLayout.controlsHeight
        func pin(_ view: NSView) {
            view.autoresizingMask = [.maxXMargin, .minYMargin]
            canvas.addSubview(view)
        }

        let button = NSButton(title: "Click", target: self, action: #selector(buttonPressed(_:)))
        button.frame = NSRect(x: 24, y: top + 12, width: 90, height: 28)
        pin(button)
        self.button = button

        let label = NSTextField(labelWithString: "0")
        label.frame = NSRect(x: 118, y: top + 16, width: 30, height: 20)
        label.textColor = .black
        pin(label)
        clickLabel = label

        let text = NSTextField(frame: NSRect(x: 150, y: top + 14, width: 170, height: 24))
        text.placeholderString = "text"
        text.delegate = self
        text.identifier = NSUserInterfaceItemIdentifier("fixture-text")
        pin(text)
        textField = text

        let secure = NSSecureTextField(frame: NSRect(x: 330, y: top + 14, width: 120, height: 24))
        secure.placeholderString = "secure"
        secure.delegate = self
        secure.identifier = NSUserInterfaceItemIdentifier("fixture-secure")
        pin(secure)
        secureField = secure

        let pop = NSPopUpButton(frame: NSRect(x: 460, y: top + 12, width: 130, height: 28), pullsDown: false)
        pop.addItems(withTitles: ["Alpha", "Beta", "Gamma", "Delta"])
        pop.target = self
        pop.action = #selector(popUpChanged(_:))
        pin(pop)
        popUpButton = pop

        let copy = NSButton(title: "Copy", target: self, action: #selector(menuCopy(_:)))
        copy.frame = NSRect(x: 470, y: top + 62, width: 90, height: 28)
        pin(copy)
        copyButton = copy

        let scroll = NSScrollView(frame: NSRect(x: 40, y: top + 50, width: 420, height: 56))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 56))
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.string = (1...40).map { "Fixture line \($0)" }.joined(separator: "\n")
        view.delegate = self
        scroll.documentView = view
        pin(scroll)
        scrollView = scroll
        textView = view
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView,
                                               queue: .main) { [weak self] _ in
            guard let self, let scroll = self.scrollView else { return }
            self.log.write("scrolled", ["offset": Double(scroll.contentView.bounds.origin.y)])
        }
    }

    @objc private func buttonPressed(_ sender: Any?) {
        buttonClicks += 1
        clickLabel?.stringValue = String(buttonClicks)
        log.write("button", ["clicks": buttonClicks])
    }

    @objc private func popUpChanged(_ sender: Any?) {
        log.write("popUpSelected", ["title": popUpButton?.titleOfSelectedItem ?? ""])
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        // The secure field's content is the test's own synthetic text; only its length is logged,
        // as a real app would treat it.
        if field === secureField {
            log.write("secureTextChanged", ["length": field.stringValue.utf16.count])
        } else {
            log.write("textChanged", ["value": field.stringValue])
        }
    }

    func textDidChange(_ notification: Notification) {
        log.write("textViewChanged", ["length": textView?.string.utf16.count ?? 0])
    }

    // MARK: Window delegate

    func windowDidMove(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === window else { return }
        log.write("windowMoved", ["frame": list(cgRect(w.frame))])
    }

    func windowDidResize(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === window else { return }
        log.write("windowResized", ["frame": list(cgRect(w.frame))])
    }

    func windowDidBecomeKey(_ notification: Notification) {
        log.write("windowKey", ["window": (notification.object as? NSWindow)?.windowNumber ?? 0])
    }

    func windowDidResignKey(_ notification: Notification) {
        log.write("windowNotKey", ["window": (notification.object as? NSWindow)?.windowNumber ?? 0])
    }

    // MARK: State

    private func describe(_ w: NSWindow?) -> Any {
        guard let w, w.isVisible else { return NSNull() }
        return ["window": w.windowNumber, "frame": list(cgRect(w.frame)), "level": w.level.rawValue] as [String: Any]
    }

    private struct VisibleWindow {
        let id: Int, pid: pid_t, layer: Int
        let rect: CGRect
    }

    private func visibleWindows() -> [VisibleWindow] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let rows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.width >= 2, rect.height >= 2,
                  let id = row[kCGWindowNumber as String] as? Int, let pid = row[kCGWindowOwnerPID as String] as? Int32,
                  let layer = row[kCGWindowLayer as String] as? Int, layer >= 0,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            return VisibleWindow(id: id, pid: pid, layer: layer, rect: rect)
        }
    }

    private func previewPlacement() -> CGRect? {
        let foreign = visibleWindows().filter { $0.pid != getpid() }
        var best: CGRect?, bestOverlap = CGFloat.infinity
        for size in [CGSize(width: 640, height: 480), CGSize(width: 420, height: 300), CGSize(width: 320, height: 220)] {
            for screen in NSScreen.screens {
                let area = cgRect(screen.visibleFrame).insetBy(dx: 4, dy: 4)
                guard area.width >= size.width, area.height >= size.height else { continue }
                let blockers = foreign.map(\.rect).filter { $0.intersects(area) }
                let xs = [area.minX, area.maxX - size.width] + blockers.flatMap { [$0.minX - size.width - 1, $0.maxX + 1] }
                let ys = [area.minY, area.maxY - size.height] + blockers.flatMap { [$0.minY - size.height - 1, $0.maxY + 1] }
                for x in xs where x >= area.minX && x + size.width <= area.maxX {
                    for y in ys where y >= area.minY && y + size.height <= area.maxY {
                        let box = CGRect(origin: CGPoint(x: x, y: y), size: size)
                        var overlap: CGFloat = 0
                        for blocker in blockers {
                            let hit = blocker.intersection(box)
                            if !hit.isNull { overlap += hit.width * hit.height }
                        }
                        if overlap == 0 { return box }
                        let fraction = overlap / (size.width * size.height)
                        if fraction < bestOverlap { best = box; bestOverlap = fraction }
                    }
                }
            }
        }
        return best
    }

    private func secondPointStatus() -> (String, [String: Any]) {
        guard let second, second.isVisible else { return ("missing", [:]) }
        let frame = cgRect(second.frame)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard let top = visibleWindows().first(where: { $0.rect.contains(center) }) else { return ("none", [:]) }
        if top.id == second.windowNumber { return ("secondary", [:]) }
        if top.id == window.windowNumber { return ("main", [:]) }
        let owner = NSRunningApplication(processIdentifier: top.pid)
        let bundle = owner?.bundleIdentifier
        let ownerClass: String
        if let bundle, bundle.hasPrefix("com.apple.") { ownerClass = bundle }
        else if bundle != nil { ownerClass = "third-party-app" }
        else { ownerClass = "unbundled-or-system" }
        var cover: [String: Any] = ["layer": top.layer, "bounds": list(top.rect), "ownerClass": ownerClass]
        if bundle == "com.apple.dock" {
            cover["ownerPID"] = Int(top.pid)
            cover["systemDockExecutable"] = owner?.executableURL?.standardizedFileURL.path ==
                "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
        }
        return ("other", cover)
    }

    private func nativeHitAtSecondCenter() -> [String: Any] {
        guard let second, second.isVisible else { return [:] }
        let appKitPoint = NSPoint(x: second.frame.midX, y: second.frame.midY)
        let id = NSWindow.windowNumber(at: appKitPoint, belowWindowWithWindowNumber: 0)
        var out: [String: Any] = ["mouseWindow": id]
        if let row = visibleWindows().first(where: { $0.id == id }) { out["mousePID"] = Int(row.pid) }
        guard AXIsProcessTrusted() else { out["axStatus"] = "notTrusted"; return out }
        let point = cgRect(second.frame)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var hit: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(system, Float(point.midX), Float(point.midY), &hit)
        out["axStatus"] = status.rawValue
        guard status == .success, let hit else { return out }
        var pid: pid_t = 0
        if AXUIElementGetPid(hit, &pid) == .success { out["axPID"] = Int(pid) }
        AXUIElementSetMessagingTimeout(hit, 0.2)
        typealias WindowLookup = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return out }
        var holder: CFTypeRef?
        var idAX = CGWindowID(0)
        let lookup = unsafeBitCast(symbol, to: WindowLookup.self)
        if AXUIElementCopyAttributeValue(hit, kAXWindowAttribute as CFString, &holder) == .success,
           let holder, CFGetTypeID(holder) == AXUIElementGetTypeID(),
           lookup(holder as! AXUIElement, &idAX) == 0 { out["axWindow"] = Int(idAX) }
        else if lookup(hit, &idAX) == 0 { out["axWindow"] = Int(idAX) }
        return out
    }

    /// A control's frame in points from the top-left corner of the window frame.
    private func controlFrame(_ view: NSView?) -> [Double]? {
        guard let view else { return nil }
        let r = view.convert(view.bounds, to: nil)
        return [Double(r.minX), Double(window.frame.height - r.maxY), Double(r.width), Double(r.height)]
    }

    func state() -> [String: Any] {
        var out: [String: Any] = [
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "role": options.role.rawValue,
            "window": window.windowNumber,
            "frame": list(cgRect(window.frame)),
            "content": [Double(window.contentView?.bounds.width ?? 0), Double(window.contentView?.bounds.height ?? 0)],
            "scale": Double(window.backingScaleFactor),
            "visible": window.isVisible,
            "miniaturized": window.isMiniaturized,
            "hidden": NSApp.isHidden,
            "active": NSApp.isActive,
            "key": window.isKeyWindow,
            "second": describe(second),
            "popup": describe(popup),
            "overlay": describe(overlay),
            "panel": describe(panel),
            "events": log.count,
        ]
        if let canvas {
            let size = canvas.bounds.size
            out["tick"] = canvas.tick
            out["heavy"] = canvas.heavy
            out["detail"] = canvas.detail.rawValue
            out["detailCell"] = Double(FixtureLayout.detailCell)
            out["field"] = Double(FixtureLayout.fieldHeight(size))
            out["blockX"] = Double(canvas.blockX)
            out["patch"] = [canvas.patchColor.r, canvas.patchColor.g, canvas.patchColor.b]
            out["regions"] = FixtureLayout.regions(size: size, patch: canvas.patchColor, blockX: canvas.blockX)
            out["text"] = textField?.stringValue ?? ""
            out["secureLength"] = secureField?.stringValue.utf16.count ?? 0
            out["buttonClicks"] = buttonClicks
            out["popUp"] = popUpButton?.titleOfSelectedItem ?? ""
            out["scrollOffset"] = Double(scrollView?.contentView.bounds.origin.y ?? 0)
            // Where the controls are, in points from the top-left corner of the window frame (the
            // rectangle the window list reports), for input tests.
            var controls: [String: Any] = [:]
            let named: [(String, NSView?)] = [("button", button), ("text", textField), ("secure", secureField),
                                              ("popup", popUpButton), ("scroll", scrollView),
                                              ("copy", copyButton)]
            for (name, view) in named {
                if let frame = controlFrame(view) { controls[name] = frame }
            }
            out["controls"] = controls
            out["clip"] = clipboard.mode.rawValue
        }
        if let solid {
            out["color"] = [solid.color.r, solid.color.g, solid.color.b]
        }
        return out
    }

    // MARK: Commands

    private func number(_ parts: [String], _ index: Int) -> CGFloat? {
        index < parts.count ? Double(parts[index]).map { CGFloat($0) } : nil
    }

    private func solidWindow(frame: CGRect, color: FixtureLayout.RGB, level: NSWindow.Level, titled: Bool = false) -> NSWindow {
        let w = NSWindow(contentRect: appKitRect(frame), styleMask: titled ? [.titled, .closable] : [.borderless],
                         backing: .buffered, defer: false)
        w.isOpaque = true
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        w.level = level
        w.animationBehavior = .none
        w.contentView = SolidView(color: color)
        return w
    }

    /// Executes one command and answers with one JSON line.
    func run(_ parts: [String]) {
        commandCount += 1
        let name = parts[0]
        var error: String?
        // Synchronous drawing, so that the reply is sent after the new picture reached the window.
        var redraw = true

        switch name {
        case "ping", "state", "preview-status":
            redraw = false
        case "preview-place":
            if let chosen = previewPlacement() { window.setFrame(appKitRect(chosen), display: true) }
            else { error = "no usable display area for fixture" }
        case "move":
            if let x = number(parts, 1), let y = number(parts, 2) {
                let size = window.frame.size
                window.setFrame(appKitRect(CGRect(x: x, y: y, width: size.width, height: size.height)), display: true)
            } else { error = "move x y" }
        case "resize":
            if let w = number(parts, 1), let h = number(parts, 2), w >= 64, h >= 64 {
                let origin = cgRect(window.frame).origin
                window.setFrame(appKitRect(CGRect(x: origin.x, y: origin.y, width: w, height: h)), display: true)
            } else { error = "resize w h" }
        case "frame":
            if let x = number(parts, 1), let y = number(parts, 2), let w = number(parts, 3), let h = number(parts, 4), w >= 64, h >= 64 {
                window.setFrame(appKitRect(CGRect(x: x, y: y, width: w, height: h)), display: true)
            } else { error = "frame x y w h" }
        case "patch":
            if let r = number(parts, 1), let g = number(parts, 2), let b = number(parts, 3), let canvas {
                canvas.patchColor = (Int(r), Int(g), Int(b))
            } else { error = "patch r g b" }
        case "color":
            if let r = number(parts, 1), let g = number(parts, 2), let b = number(parts, 3), let solid {
                solid.color = (Int(r), Int(g), Int(b))
            } else { error = "color r g b (occluder only)" }
        case "anim":
            animTimer?.invalidate()
            animTimer = nil
            solid?.animating = false
            if parts.count > 1, parts[1] == "on" {
                let hz = max(1, min(120, Double(number(parts, 2) ?? 30)))
                solid?.animating = true
                let timer = Timer(timeInterval: 1 / hz, repeats: true) { [weak self] _ in
                    self?.canvas?.tick += 1
                    self?.solid?.tick += 1
                }
                RunLoop.main.add(timer, forMode: .common)
                animTimer = timer
            }
        case "heavy":
            canvas?.heavy = parts.count > 1 && parts[1] == "on"
        case "detail":
            // detail on|shift|noise|off
            let word = parts.count > 1 ? parts[1] : "off"
            if let mode = FixtureCanvasView.Detail(rawValue: word == "on" ? "shift" : word) {
                canvas?.detail = mode
            } else {
                error = "detail on|shift|noise|off"
            }
        case "step":
            canvas?.tick += max(1, Int(number(parts, 1) ?? 1))
        case "second":
            if parts.count > 1, parts[1] == "front" {
                second?.orderFrontRegardless()
            } else if parts.count > 1, parts[1] == "activate" {
                NSApp.activate(ignoringOtherApps: true)
                second?.makeKeyAndOrderFront(nil)
            } else if parts.count > 1, parts[1] == "on" || parts[1] == "covered" {
                let base = cgRect(window.frame)
                let frame = CGRect(x: number(parts, 2) ?? base.maxX + 40, y: number(parts, 3) ?? base.minY + 40,
                                   width: number(parts, 4) ?? 240, height: number(parts, 5) ?? 160)
                second?.orderOut(nil)
                let covered = parts[1] == "covered"
                let w = solidWindow(frame: frame, color: FixtureLayout.second, level: .normal, titled: covered)
                w.orderFrontRegardless()
                second = w
                if covered { window.orderFrontRegardless() }
            } else {
                second?.orderOut(nil)
                second = nil
            }
        case "popup":
            popup?.orderOut(nil)
            popup = nil
            let base = cgRect(window.frame)
            if parts.count > 1, parts[1] == "inside" {
                let w = solidWindow(frame: CGRect(x: base.minX + 100, y: base.minY + 100, width: 160, height: 100),
                                    color: FixtureLayout.popup, level: .popUpMenu)
                w.orderFrontRegardless()
                popup = w
            } else if parts.count > 1, parts[1] == "outside" {
                // Sticks 100 pt out to the right and 60 pt below the main window.
                let w = solidWindow(frame: CGRect(x: base.maxX - 100, y: base.maxY - 60, width: 200, height: 120),
                                    color: FixtureLayout.popup, level: .popUpMenu)
                w.orderFrontRegardless()
                popup = w
            } else if parts.count > 1, parts[1] != "off" {
                error = "popup inside|outside|off"
            }
        case "overlay":
            overlay?.orderOut(nil)
            overlay = nil
            if parts.count > 1, parts[1] == "on", let screen = NSScreen.screens.first {
                // A window of this app on a non-zero layer covering the whole display: what an in-app
                // screenshot tool shows. It ignores the mouse, so it cannot swallow a local click.
                let w = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                w.isOpaque = true
                w.hasShadow = false
                w.isReleasedWhenClosed = false
                w.level = .screenSaver
                w.ignoresMouseEvents = true
                // `overlay on 0.05`: nearly transparent, so a test does not blank the screen of
                // whoever sits at the Mac. The overlay rule looks at layer and coverage only.
                if parts.count > 2, let alpha = Double(parts[2]), alpha > 0, alpha < 1 {
                    w.isOpaque = false
                    w.alphaValue = alpha
                }
                w.contentView = SolidView(color: FixtureLayout.overlay)
                w.orderFrontRegardless()
                overlay = w
            }
        case "openpanel":
            let p = NSOpenPanel()
            panel = p
            if parts.count > 1, parts[1] == "sheet" {
                p.beginSheetModal(for: window) { _ in }
            } else {
                p.begin { _ in }
            }
        case "closepanel":
            panel?.cancel(nil)
            panel = nil
        case "menu":
            let menu = NSMenu()
            for i in 0..<6 { menu.addItem(withTitle: "Fixture item \(i)", action: nil, keyEquivalent: "") }
            let seconds = Double(number(parts, 1) ?? 2)
            let timer = Timer(timeInterval: seconds, repeats: false) { _ in menu.cancelTrackingWithoutAnimation() }
            RunLoop.main.add(timer, forMode: .common)
            log.write("menuOpen")
            // Blocks in the menu tracking loop until the timer cancels it.
            if let canvas { menu.popUp(positioning: nil, at: NSPoint(x: canvas.bounds.width - 60, y: 40), in: canvas) }
            log.write("menuClosed")
        case "mini": window.miniaturize(nil)
        case "demini": window.deminiaturize(nil)
        case "orderout": window.orderOut(nil)
        case "orderfront": window.orderFrontRegardless()
        case "back": window.order(.below, relativeTo: 0)
        case "hide": NSApp.hide(nil)
        case "unhide": NSApp.unhideWithoutActivation()
        case "activate":
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        case "focus":
            switch parts.count > 1 ? parts[1] : "none" {
            case "text": window.makeFirstResponder(textField)
            case "secure": window.makeFirstResponder(secureField)
            case "textview": window.makeFirstResponder(textView)
            default: window.makeFirstResponder(nil)
            }
        case "clip":
            // clip text|image|file|files|concealed|unreadable|none: what "Copy" writes from now on.
            if parts.count > 1, let mode = FixtureClipboard.Mode(rawValue: parts[1]) {
                clipboard.mode = mode
            } else {
                error = "clip text|image|file|files|concealed|unreadable|none"
            }
            redraw = false
        case "copy":
            // The same action as the menu item and the button, without an input event.
            menuCopy(nil)
            redraw = false
        case "paste":
            menuPaste(nil)
            redraw = false
        case "clear":
            textField?.stringValue = ""
            secureField?.stringValue = ""
            buttonClicks = 0
            clickLabel?.stringValue = "0"
        case "quit":
            log.write("quit")
            Reply.send(["ok": true, "cmd": "quit", "id": commandCount])
            exit(0)
        default:
            error = "unknown command"
            redraw = false
        }

        if redraw {
            for w in [window, second, popup, overlay] { w?.displayIfNeeded() }
            CATransaction.flush()
        }
        log.write("command", ["cmd": parts.joined(separator: " "), "ok": error == nil])
        var reply = state()
        if name == "preview-status" {
            let (owner, cover) = secondPointStatus()
            reply["ownerAtSecondCenter"] = owner
            reply["cover"] = cover
            reply["inputHit"] = nativeHitAtSecondCenter()
            reply["secondaryKey"] = second?.isKeyWindow ?? false
            if let screen = window.screen { reply["visibleArea"] = list(cgRect(screen.visibleFrame)) }
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier { reply["systemFrontPID"] = Int(pid) }
            if let point = CGEvent(source: nil)?.location { reply["physicalCursor"] = [Double(point.x), Double(point.y)] }
        }
        reply["cmd"] = name
        reply["id"] = commandCount
        reply["ok"] = error == nil
        if let error { reply["error"] = error }
        Reply.send(reply)
    }
}
