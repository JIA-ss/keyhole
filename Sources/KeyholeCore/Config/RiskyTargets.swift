import Foundation

/// Built-in list of applications that give whoever controls them the run of the Mac: terminals,
/// browsers, Finder, IDEs, agent apps, System Settings, script and automation tools, credential
/// stores (design 6.1, 10.6).
///
/// `serve` refuses such a target without `--i-understand-full-access`. The list is a convenience, not
/// a boundary: any app that can run commands, browse the web or read files belongs here in spirit.
///
/// Identifiers marked "checked" were read from the app's Info.plist on macOS 27 during development;
/// the others are from public documentation and are unverified (uncertainty register, item 24).
public enum RiskyTargets {
    public enum Category: String, Sendable, Equatable, CaseIterable {
        case terminal, browser, fileManager, ide, agent, systemSettings, automation, credentials, remoteAccess
    }

    /// Exact bundle identifiers, lower-cased.
    static let exact: [String: Category] = [
        // Terminals
        "com.apple.terminal": .terminal,                 // checked
        "com.googlecode.iterm2": .terminal,
        "dev.warp.warp-stable": .terminal,
        "net.kovidgoyal.kitty": .terminal,
        "com.github.wez.wezterm": .terminal,
        "org.alacritty": .terminal,
        "com.mitchellh.ghostty": .terminal,
        "co.zeit.hyper": .terminal,
        "org.tabby": .terminal,
        // Browsers
        "com.apple.safari": .browser,                    // checked
        "com.apple.safaritechnologypreview": .browser,
        "com.google.chrome": .browser,                   // checked
        "com.google.chrome.beta": .browser,
        "com.google.chrome.dev": .browser,
        "com.google.chrome.canary": .browser,
        "org.chromium.chromium": .browser,
        "org.mozilla.firefox": .browser,
        "org.mozilla.firefoxdeveloperedition": .browser,
        "org.mozilla.nightly": .browser,
        "com.microsoft.edgemac": .browser,
        "com.brave.browser": .browser,
        "company.thebrowser.browser": .browser,
        "company.thebrowser.dia": .browser,
        "com.operasoftware.opera": .browser,
        "com.vivaldi.vivaldi": .browser,
        "com.kagi.kagimacos": .browser,
        "app.zen-browser.zen": .browser,
        "com.duckduckgo.macos.browser": .browser,
        // File managers
        "com.apple.finder": .fileManager,                // checked
        "com.binarynights.forklift-3": .fileManager,
        "com.cocoatech.pathfinder": .fileManager,
        // IDEs and editors with a terminal or task runner
        "com.apple.dt.xcode": .ide,                      // checked
        "com.microsoft.vscode": .ide,
        "com.microsoft.vscodeinsiders": .ide,
        "com.vscodium": .ide,
        "com.todesktop.230313mzl4w4u92": .ide,           // Cursor
        "com.exafunction.windsurf": .ide,
        "dev.zed.zed": .ide,
        "com.sublimetext.4": .ide,
        "com.panic.nova": .ide,
        "com.google.android.studio": .ide,
        // Agent and assistant apps with file, shell or computer-use tools
        "com.anthropic.claudefordesktop": .agent,
        "com.openai.chat": .agent,
        "com.openai.codex": .agent,
        "com.openai.atlas": .agent,
        // System Settings
        "com.apple.systempreferences": .systemSettings,  // checked
        // Script and automation tools
        "com.apple.scripteditor2": .automation,          // checked
        "com.apple.automator": .automation,              // checked
        "com.apple.shortcuts": .automation,              // checked
        "com.runningwithcrayons.alfred": .automation,
        "com.raycast.macos": .automation,
        "org.hammerspoon.hammerspoon": .automation,
        "com.stairways.keyboardmaestro.editor": .automation,
        // Credential stores
        "com.apple.keychainaccess": .credentials,        // checked
        "com.apple.passwords": .credentials,             // checked
        "com.1password.1password": .credentials,
        "com.agilebits.onepassword7": .credentials,
        "com.bitwarden.desktop": .credentials,
        // Remote access to other machines
        "com.apple.screensharing": .remoteAccess,        // checked
        "com.apple.remotedesktop": .remoteAccess,
    ]

    /// Identifier prefixes, lower-cased (vendor families with many products).
    static let prefixes: [(prefix: String, category: Category)] = [
        ("com.jetbrains.", .ide),
        ("com.google.chrome.", .browser),
        ("org.mozilla.", .browser),
        ("com.microsoft.edgemac.", .browser),
        ("com.brave.browser.", .browser),
    ]

    /// The category of a bundle identifier, or `nil` when it is not on the list. Case-insensitive.
    public static func category(of bundleId: String) -> Category? {
        let id = bundleId.lowercased()
        if let c = exact[id] { return c }
        return prefixes.first { id.hasPrefix($0.prefix) }?.category
    }

    public static func isRisky(_ bundleId: String) -> Bool {
        category(of: bundleId) != nil
    }

    /// The warning printed and audited for full-access targets (design 10.6, README wording rule).
    public static let warning = "If the target app can run commands, browse the web or read files, "
        + "the remote user can too; for such apps the password is equivalent to your macOS account."
}

/// How the target draws and handles input; selects input recipes (design 6.1).
public enum TargetKind: String, Sendable, Equatable, CaseIterable {
    case appkit
    case chromium
    case qt
}

/// Whether `serve` may start with this target.
public enum FullAccessRule {
    public enum Verdict: Sendable, Equatable {
        case allowed
        /// Allowed, but print and audit `RiskyTargets.warning`.
        case allowedWithWarning
        /// Refuse to start: `--i-understand-full-access` is required.
        case needsAcknowledgement
    }

    /// The rule of 6.1: a listed bundle id or a Chromium-based target needs the acknowledgement flag.
    public static func evaluate(bundleId: String?, kind: TargetKind, acknowledged: Bool) -> Verdict {
        let risky = (bundleId.map(RiskyTargets.isRisky) ?? false) || kind == .chromium
        if !risky { return .allowed }
        return acknowledged ? .allowedWithWarning : .needsAcknowledgement
    }
}
