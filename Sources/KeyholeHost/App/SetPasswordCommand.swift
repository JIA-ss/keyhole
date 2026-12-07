import Foundation
import KeyholeCore

/// `keyhole set-password [--lan] [--generate]` (alias `passwd`), `keyhole unlock-logins`
/// (design 10.1, 10.3, 11).
///
/// A password is read from the terminal without echo, or from standard input when that is not a
/// terminal. It is never taken from the command line or the environment.
public enum SetPasswordCommand {
    public enum Failure: Error, Equatable {
        /// `--lan` before any main password exists.
        case mainPasswordMissing
        case weak(PasswordHash.Problem)
        case io(String)

        public var message: String {
            switch self {
            case .mainPasswordMissing:
                return "set the main password first (keyhole set-password), then the LAN password"
            case .weak(.tooShort):
                return "the password must have at least \(PasswordHash.minimumLength) characters"
            case .weak(.tooLong):
                return "the password is longer than \(WireLimits.maxPasswordBytes) bytes"
            case .weak(.controlCharacter):
                return "the password contains a control character or line break"
            case .io(let text):
                return text
            }
        }
    }

    /// The new contents of `auth.json` after setting one password. Pure apart from the random salt.
    /// Setting the main password keeps an existing LAN password, and the other way round.
    public static func updated(existing: AuthFile?, password: String, lan: Bool,
                               iterations: Int = PasswordHash.defaultIterations) -> Result<AuthFile, Failure> {
        if let problem = PasswordHash.problem(with: password) { return .failure(.weak(problem)) }
        let record = PasswordHash.makeRecord(password: password, iterations: iterations)
        if lan {
            guard var file = existing else { return .failure(.mainPasswordMissing) }
            file.lan = record
            return .success(file)
        }
        return .success(AuthFile(main: record, lan: existing?.lan))
    }

    /// Sets a password in `directory`. Used by the command and by tests.
    public static func apply(password: String, lan: Bool, directory: StateDirectory,
                             iterations: Int = PasswordHash.defaultIterations) -> Result<Void, Failure> {
        let existing: AuthFile?
        switch directory.loadAuth() {
        case .loaded(let file): existing = file
        case .missing: existing = nil
        case .invalid:
            // An unreadable file is replaced when the main password is set; a LAN password alone
            // cannot repair it.
            existing = nil
        }
        switch updated(existing: existing, password: password, lan: lan, iterations: iterations) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let file):
            do throws(StateDirectory.IOError) {
                try directory.writeAuth(file)
                return .success(())
            } catch {
                return .failure(.io(error.message))
            }
        }
    }

    /// Reads one line from `/dev/tty` with echo switched off.
    static func readFromTerminal(prompt: String) -> String? {
        guard let tty = fopen("/dev/tty", "r+") else { return nil }
        defer { fclose(tty) }
        let fd = fileno(tty)
        var original = termios()
        guard tcgetattr(fd, &original) == 0 else { return nil }
        var silent = original
        silent.c_lflag &= ~tcflag_t(ECHO)
        guard tcsetattr(fd, TCSAFLUSH, &silent) == 0 else { return nil }
        defer { _ = tcsetattr(fd, TCSAFLUSH, &original) }
        fputs(prompt, tty)
        fflush(tty)
        var buffer = [CChar](repeating: 0, count: 4096)
        let got = fgets(&buffer, Int32(buffer.count), tty)
        fputs("\n", tty)
        fflush(tty)
        guard got != nil else { return nil }
        return trimLineEnd(String(cString: buffer))
    }

    static func trimLineEnd(_ line: String) -> String {
        // On scalars: "\r\n" is one Character, which a suffix test for "\n" does not match.
        var scalars = Substring(line).unicodeScalars
        while let last = scalars.last, last == "\n" || last == "\r" { scalars.removeLast() }
        return String(scalars)
    }

    /// The command. Returns the process exit code.
    public static func run(lan: Bool, generate: Bool, environment: [String: String]) -> Int32 {
        let directory = StateDirectory.resolve(environment: environment)
        let which = lan ? "LAN password" : "password"

        let password: String
        if generate {
            password = PasswordHash.generate()
        } else if isatty(STDIN_FILENO) != 0 {
            guard let first = readFromTerminal(prompt: "New \(which) (at least \(PasswordHash.minimumLength) characters): "),
                  let second = readFromTerminal(prompt: "Repeat: ") else {
                CLI.error("cannot read from the terminal")
                return CLI.exitFailure
            }
            guard first == second else {
                CLI.error("the two entries differ; nothing was changed")
                return CLI.exitFailure
            }
            password = first
        } else {
            // Not a terminal: the first line of standard input.
            guard let line = readLine(strippingNewline: true) else {
                CLI.error("no password on standard input")
                return CLI.exitFailure
            }
            password = trimLineEnd(line)
        }

        switch apply(password: password, lan: lan, directory: directory) {
        case .failure(let failure):
            CLI.error(failure.message)
            return CLI.exitFailure
        case .success:
            if generate {
                // The only time the generated password is shown.
                print(password)
            }
            CLI.note("\(lan ? "LAN password" : "main password") set in \(directory.authPath)")
            CLI.note("a running 'keyhole serve' picks it up within a few seconds and signs everyone out")
            return CLI.exitOK
        }
    }

    /// `keyhole unlock-logins`: asks a running `serve` to clear its login locks, or clears the
    /// persisted counters directly when none is running.
    public static func unlockLogins(environment: [String: String]) -> Int32 {
        let directory = StateDirectory.resolve(environment: environment)
        do throws(StateDirectory.IOError) {
            if let fd = try directory.acquireServeLock() {
                // No `serve` holds the lock: edit limiter.json here. Revoked device ids stay revoked.
                defer { close(fd) }
                var limiter = LoginLimiter(restoring: directory.loadLimiter())
                limiter.unlockAll()
                directory.saveLimiter(limiter.persisted)
                unlink(directory.unlockRequestPath)
                CLI.note("login locks cleared")
            } else {
                try StateDirectory.writePrivate(Data("unlock\n".utf8), to: directory.unlockRequestPath)
                CLI.note("asked the running server to clear its login locks")
            }
            return CLI.exitOK
        } catch {
            CLI.error(error.message)
            return CLI.exitFailure
        }
    }
}
