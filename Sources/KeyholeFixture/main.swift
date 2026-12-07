import AppKit

// KeyholeFixture: the self-made test window app (design section 3.3).
//
// It is the only application the capture and input tests are allowed to target. It shows a window of
// known colour regions and real AppKit controls, takes commands on standard input, answers each with
// one JSON line on standard output and, with --log, writes every event it receives to a JSON-lines
// file. With --role occluder it is a plain coloured window of another process, used to cover the
// main fixture.

guard let options = FixtureOptions.parse(CommandLine.arguments) else {
    FileHandle.standardError.write(Data((FixtureOptions.usage + "\n").utf8))
    exit(2)
}

// Standard output carries one JSON line per reply; a reader that went away must not kill the app
// through SIGPIPE before the end-of-input rule ends it.
signal(SIGPIPE, SIG_IGN)

let application = NSApplication.shared
application.setActivationPolicy(options.regular ? .regular : .accessory)
let controller = FixtureController(options: options)
application.delegate = controller
application.run()
