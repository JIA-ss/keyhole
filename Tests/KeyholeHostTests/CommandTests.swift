import XCTest
import KeyholeCore
@testable import KeyholeHost

/// The support directory, passwords on disk, and the parts of the commands that run without a
/// server (design 10.1, 11).
final class StateDirectoryTests: XCTestCase {
    func testTheDirectoryAndItsFilesArePrivate() throws {
        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        try directory.ensure()
        XCTAssertEqual(StateDirectory.mode(of: directory.path), 0o700)
        XCTAssertEqual(StateDirectory.mode(of: directory.controlDirectory), 0o700)

        try directory.writeAuth(Fixtures.storedAuth(lan: true))
        XCTAssertEqual(StateDirectory.mode(of: directory.authPath), 0o600)
        XCTAssertEqual(directory.loadAuth(), .loaded(try AuthFile.decode(XCTUnwrap(StateDirectory.readSmall(directory.authPath)))))

        let key = try directory.loadOrCreateDeviceKey()
        XCTAssertEqual(key.count, DeviceCookie.keyBytes)
        XCTAssertEqual(StateDirectory.mode(of: directory.deviceKeyPath), 0o600)
        XCTAssertEqual(try directory.loadOrCreateDeviceKey(), key, "stable across restarts")

        // No temporary files are left behind.
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(names, ["auth.json", "control", "device.key"])
    }

    func testALooseDirectoryIsTightened() throws {
        let path = Fixtures.temporaryDirectory(self)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        try StateDirectory(path: path).ensure()
        XCTAssertEqual(StateDirectory.mode(of: path), 0o700)
    }

    func testAuthLoadStates() throws {
        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        XCTAssertEqual(directory.loadAuth(), .missing)
        try directory.ensure()
        try StateDirectory.writePrivate(Data("{not json".utf8), to: directory.authPath)
        guard case .invalid = directory.loadAuth() else { return XCTFail("expected invalid") }
    }

    func testTheEnvironmentOverrideMovesTheDirectory() {
        XCTAssertEqual(StateDirectory.resolve(environment: ["KEYHOLE_STATE_DIR": "/nonexistent/keyhole-state"]).path,
                       "/nonexistent/keyhole-state")
        let standard = StateDirectory.resolve(environment: [:]).path
        XCTAssertTrue(standard.hasSuffix("/Library/Application Support/Keyhole"))
        XCTAssertFalse(standard.hasPrefix("~"))
        XCTAssertEqual(StateDirectory.resolve(environment: ["KEYHOLE_STATE_DIR": ""]).path, standard)
    }

    func testTheServeLockIsExclusive() throws {
        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        let first = try XCTUnwrap(try directory.acquireServeLock())
        XCTAssertNil(try directory.acquireServeLock(), "a second holder is refused")
        close(first)
        let again = try XCTUnwrap(try directory.acquireServeLock())
        close(again)
    }

    func testLimiterStateSurvivesARestart() throws {
        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        try directory.ensure()
        XCTAssertNil(directory.loadLimiter())
        var limiter = LoginLimiter()
        let lane = LoginLimiter.Lane.key(ClientKey(PeerAddress("192.0.2.1")!))
        _ = limiter.recordFailure(lane, now: 1_800_000_000)
        directory.saveLimiter(limiter.persisted)
        XCTAssertEqual(StateDirectory.mode(of: directory.limiterPath), 0o600)
        XCTAssertEqual(directory.loadLimiter(), limiter.persisted)
    }
}

final class SetPasswordTests: XCTestCase {
    func testSettingTheMainPasswordKeepsTheLANPasswordAndTheOtherWayRound() throws {
        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        XCTAssertEqual(SetPasswordCommand.apply(password: Fixtures.lanPassword, lan: true, directory: directory, iterations: PasswordHash.minimumStoredIterations)
            .failureValue, .mainPasswordMissing)
        XCTAssertNil(SetPasswordCommand.apply(password: Fixtures.password, lan: false, directory: directory, iterations: PasswordHash.minimumStoredIterations).failureValue)
        XCTAssertNil(SetPasswordCommand.apply(password: Fixtures.lanPassword, lan: true, directory: directory, iterations: PasswordHash.minimumStoredIterations).failureValue)
        guard case .loaded(let file) = directory.loadAuth() else { return XCTFail("auth.json missing") }
        XCTAssertTrue(PasswordHash.verify(password: Fixtures.password, record: file.main))
        XCTAssertTrue(PasswordHash.verify(password: Fixtures.lanPassword, record: try XCTUnwrap(file.lan)))

        XCTAssertNil(SetPasswordCommand.apply(password: "a third long password", lan: false, directory: directory, iterations: PasswordHash.minimumStoredIterations).failureValue)
        guard case .loaded(let changed) = directory.loadAuth() else { return XCTFail("auth.json missing") }
        XCTAssertFalse(PasswordHash.verify(password: Fixtures.password, record: changed.main))
        XCTAssertEqual(changed.lan, file.lan)
        XCTAssertEqual(StateDirectory.mode(of: directory.authPath), 0o600)

        // The file holds a salted hash, never the password.
        let text = String(decoding: try XCTUnwrap(StateDirectory.readSmall(directory.authPath)), as: UTF8.self)
        XCTAssertFalse(text.contains("third"))
        XCTAssertTrue(text.contains("pbkdf2-sha256"))
    }

    func testWeakPasswordsAreRefusedAndNothingIsWritten() {
        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        XCTAssertEqual(SetPasswordCommand.apply(password: "short", lan: false, directory: directory).failureValue, .weak(.tooShort))
        XCTAssertEqual(SetPasswordCommand.apply(password: "line\nbreak inside it", lan: false, directory: directory).failureValue,
                       .weak(.controlCharacter))
        XCTAssertEqual(directory.loadAuth(), .missing)
    }

    func testLineEndingsAreTrimmedFromInput() {
        XCTAssertEqual(SetPasswordCommand.trimLineEnd("secret words here\r\n"), "secret words here")
        XCTAssertEqual(SetPasswordCommand.trimLineEnd(" keeps spaces \n"), " keeps spaces ")
    }

    func testUnlockLoginsWithoutARunningServerClearsThePersistedCount() throws {
        let path = Fixtures.temporaryDirectory(self)
        let directory = StateDirectory(path: path)
        try directory.ensure()
        var limiter = LoginLimiter()
        for _ in 0..<5 { _ = limiter.recordFailure(.key(ClientKey(PeerAddress("192.0.2.1")!)), now: Date().timeIntervalSince1970) }
        directory.saveLimiter(limiter.persisted)
        XCTAssertFalse(directory.loadLimiter()?.daily.isEmpty ?? true, "failures were counted")
        // What the command leaves is what a limiter holds after the same unlock.
        var expected = LoginLimiter(restoring: directory.loadLimiter())
        expected.unlockAll()
        XCTAssertEqual(SetPasswordCommand.unlockLogins(environment: ["KEYHOLE_STATE_DIR": path]), 0)
        XCTAssertEqual(directory.loadLimiter(), expected.persisted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.unlockRequestPath))
    }

    func testUnlockLoginsWithARunningServerLeavesARequestFile() throws {
        let path = Fixtures.temporaryDirectory(self)
        let directory = StateDirectory(path: path)
        let held = try XCTUnwrap(try directory.acquireServeLock())
        defer { close(held) }
        XCTAssertEqual(SetPasswordCommand.unlockLogins(environment: ["KEYHOLE_STATE_DIR": path]), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.unlockRequestPath))
        XCTAssertEqual(StateDirectory.mode(of: directory.unlockRequestPath), 0o600)
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}

final class ControlWatcherTests: XCTestCase {
    func testLocalAttentionUsesOnlyTheRunningInstancesStateDirectoryAndIsConsumedOnce() throws {
        let path = Fixtures.temporaryDirectory(self)
        let directory = StateDirectory(path: path)
        let env = ["KEYHOLE_STATE_DIR": path]
        XCTAssertEqual(ControlWatcher.requestAttention(environment: env), CLI.exitFailure)
        let held = try XCTUnwrap(try directory.acquireServeLock())
        defer { close(held) }
        let watcher = ControlWatcher(directory: directory, queue: DispatchQueue(label: "test"), watchPasswords: false)
        var requests = 0
        watcher.onAttentionRequest = { _ in requests += 1 }
        XCTAssertEqual(ControlWatcher.requestAttention(environment: env), CLI.exitOK)
        XCTAssertEqual(StateDirectory.readSmall(directory.attentionRequestPath), Data())
        XCTAssertEqual(StateDirectory.mode(of: directory.attentionRequestPath), 0o600)
        watcher.poll()
        watcher.poll()
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.attentionRequestPath))
    }

    func testAChangedPasswordFileAndAnUnlockRequestAreNoticedOnce() throws {
        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        try directory.writeAuth(Fixtures.storedAuth())
        let watcher = ControlWatcher(directory: directory, queue: DispatchQueue(label: "test"), watchPasswords: true)
        var loads: [StateDirectory.AuthLoad] = []
        var unlocks = 0
        watcher.onPasswordFileChange = { loads.append($0) }
        watcher.onUnlockRequest = { unlocks += 1 }

        watcher.poll()
        XCTAssertTrue(loads.isEmpty, "nothing changed since start")

        let replaced = Fixtures.storedAuth(lan: true)
        try directory.writeAuth(replaced)
        watcher.poll()
        watcher.poll()
        XCTAssertEqual(loads, [.loaded(replaced)])

        try FileManager.default.removeItem(atPath: directory.authPath)
        watcher.poll()
        XCTAssertEqual(loads.last, .missing)

        try StateDirectory.writePrivate(Data("unlock\n".utf8), to: directory.unlockRequestPath)
        watcher.poll()
        watcher.poll()
        XCTAssertEqual(unlocks, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.unlockRequestPath))
    }

    func testThePasswordFileIsIgnoredWhenTheTestPasswordIsInUse() throws {
        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        try directory.ensure()
        let watcher = ControlWatcher(directory: directory, queue: DispatchQueue(label: "test"), watchPasswords: false)
        var changes = 0
        watcher.onPasswordFileChange = { _ in changes += 1 }
        try directory.writeAuth(Fixtures.storedAuth())
        watcher.poll()
        XCTAssertEqual(changes, 0)
    }
}

final class ServePlanTests: XCTestCase {
    private func flags(_ arguments: [String]) throws -> ConfigLayer {
        try ArgParser.parse(["serve"] + arguments).flags
    }

    private func environment() -> [String: String] {
        ["KEYHOLE_STATE_DIR": Fixtures.temporaryDirectory(self)]
    }

    func testAValidConfigurationPlans() throws {
        let plan = try ServeCommand.plan(flags: flags(["--target", "dev.keyhole.fixture", "--port", "9001", "--log-dir", "/nonexistent/logs"]),
                                         environment: environment(), insideAppBundle: false, underLaunchd: false).get()
        XCTAssertEqual(plan.config.port, 9001)
        XCTAssertEqual(plan.logDirectory, "/nonexistent/logs")
        XCTAssertFalse(plan.config.testPattern)
    }

    func testConfigurationErrorsAreExitCode4() throws {
        for arguments in [[], ["--target", "x", "--port", "0"], ["--target", "x", "--port", "70000"],
                          ["--target", "x", "--web-root", "/nonexistent/web-root"]] {
            switch ServeCommand.plan(flags: try flags(arguments), environment: environment(), insideAppBundle: false, underLaunchd: false) {
            case .success: XCTFail("accepted \(arguments)")
            case .failure(let failure): XCTAssertEqual(failure.code, 4, "\(arguments)")
            }
        }
    }

    func testTestOnlyFlagsAreRefusedInsideAnAppBundleAndUnderLaunchd() throws {
        for flag in ["--test-hooks", "--test-password-from-env", "--test-pattern"] {
            let layer = try flags(["--target", "dev.keyhole.fixture", flag])
            XCTAssertNoThrow(try ServeCommand.plan(flags: layer, environment: environment(), insideAppBundle: false, underLaunchd: false).get())
            for (bundle, launchd) in [(true, false), (false, true)] {
                switch ServeCommand.plan(flags: layer, environment: environment(), insideAppBundle: bundle, underLaunchd: launchd) {
                case .success: XCTFail("\(flag) accepted")
                case .failure(let failure):
                    XCTAssertEqual(failure.code, 4)
                    XCTAssertTrue(failure.message.contains(flag), failure.message)
                }
            }
        }
        // Without such a flag both contexts are fine.
        XCTAssertNoThrow(try ServeCommand.plan(flags: flags(["--target", "dev.keyhole.fixture"]), environment: environment(),
                                               insideAppBundle: true, underLaunchd: true).get())
    }

    func testTheConfigFileOfARelocatedStateDirectoryIsRead() throws {
        let environment = environment()
        let directory = StateDirectory.resolve(environment: environment)
        try directory.ensure()
        try Data(#"{"target":"dev.keyhole.fixture","port":9123}"#.utf8).write(to: URL(fileURLWithPath: directory.path + "/config.json"))
        let plan = try ServeCommand.plan(flags: ConfigLayer(), environment: environment, insideAppBundle: false, underLaunchd: false).get()
        XCTAssertEqual(plan.config.port, 9123)
    }

    func testAppBundleDetection() {
        XCTAssertTrue(SystemState.runsInsideAppBundle(executablePath: "/Applications/Keyhole.app/Contents/MacOS/Keyhole"))
        XCTAssertFalse(SystemState.runsInsideAppBundle(executablePath: "/usr/local/bin/keyhole"))
        XCTAssertFalse(SystemState.runsInsideAppBundle(executablePath: "/opt/build.app/debug/keyhole"))
        XCTAssertFalse(SystemState.runsInsideAppBundle(executablePath: nil))
    }

    func testTargetIdentityOfAnApplicationThatIsNotRunning() {
        let byBundle = SystemState.identifyTarget("dev.keyhole.not-running-\(UUID().uuidString)")
        XCTAssertFalse(byBundle.running)
        XCTAssertNotNil(byBundle.bundleId, "reverse-DNS text is taken as the bundle identifier")
        XCTAssertNil(SystemState.identifyTarget("No Such App \(UUID().uuidString)").bundleId)
        XCTAssertNil(SystemState.identifyTarget("pid:999999").bundleId)
    }
}

final class DoctorTests: XCTestCase {
    private let granted = SystemState.Permissions(capture: true, accessibility: true, postEvents: true)

    private func report(_ arguments: [String] = [], permissions: SystemState.Permissions, selfResponsible: Bool? = true,
                        prepare: (StateDirectory) throws -> Void = { try $0.writeAuth(Fixtures.storedAuth()) })
        throws -> DoctorCommand.Report {
        let path = Fixtures.temporaryDirectory(self)
        try prepare(StateDirectory(path: path))
        let flags = try ArgParser.parse(["doctor"] + arguments).flags
        return DoctorCommand.report(flags: flags, environment: ["KEYHOLE_STATE_DIR": path], permissions: permissions,
                                    selfResponsible: selfResponsible)
    }

    func testExitCodes() throws {
        XCTAssertEqual(try report(permissions: granted).exitCode, 0)
        XCTAssertEqual(try report(permissions: .init(capture: false, accessibility: true, postEvents: true)).exitCode, 2)
        XCTAssertEqual(try report(permissions: .init(capture: true, accessibility: false, postEvents: true)).exitCode, 2)
        XCTAssertEqual(try report(permissions: granted, selfResponsible: false).exitCode, 3)
        XCTAssertEqual(try report(permissions: granted, selfResponsible: nil).exitCode, 0)
        XCTAssertEqual(try report(["--target", "x", "--port", "0"], permissions: granted).exitCode, 4)
        XCTAssertEqual(try report(permissions: granted) { directory in
            try directory.ensure()
            try StateDirectory.writePrivate(Data("garbage".utf8), to: directory.authPath)
        }.exitCode, 4)
    }

    func testAMissingPasswordIsAConfigurationFailureBecauseServeWouldNotStart() throws {
        let none = try report(permissions: granted) { _ in }
        XCTAssertEqual(none.exitCode, 4)
        XCTAssertTrue(none.text.contains("set-password"))
        // The test-only environment password stands in for a stored one.
        XCTAssertEqual(try report(["--target", "dev.keyhole.fixture", "--test-password-from-env"], permissions: granted) { _ in }.exitCode,
                       0)
    }

    func testViewOnlyNeedsNoInputPermission() throws {
        let capture = SystemState.Permissions(capture: true, accessibility: false, postEvents: false)
        XCTAssertEqual(try report(["--target", "dev.keyhole.fixture", "--view-only"], permissions: capture).exitCode, 0)
        XCTAssertEqual(try report(["--target", "dev.keyhole.fixture"], permissions: capture).exitCode, 2)
    }

    func testTheReportIsValidJSONWithoutPathsOrSecrets() throws {
        let report = try report(["--target", "dev.keyhole.fixture"], permissions: granted) { directory in
            try directory.writeAuth(Fixtures.storedAuth())
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.json.serialized().utf8)) as? [String: Any])
        XCTAssertEqual(object["exit"] as? Int, 0)
        let checks = try XCTUnwrap(object["checks"] as? [[String: Any]])
        let names = checks.compactMap { $0["name"] as? String }
        for name in ["config", "password", "screen-recording", "accessibility", "post-events", "responsible-process", "web-client"] {
            XCTAssertTrue(names.contains(name), name)
        }
        XCTAssertEqual(checks.first { $0["name"] as? String == "password" }?["level"] as? String, "ok")
        XCTAssertFalse(report.json.serialized().contains(NSHomeDirectory()))
        XCTAssertFalse(report.text.isEmpty)
    }
}
