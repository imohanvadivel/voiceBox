import AppKit
import Foundation
import ServiceManagement

private final class WeakBackend {
    weak var value: BackendManager?
    init(_ value: BackendManager?) { self.value = value }
}

@MainActor
final class TestLoginService: LoginServiceControlling {
    var isAvailable = true
    var status = SMAppService.Status.notRegistered
    var starts = 0
    var children: [Process] = []

    func setEnabled(_ enabled: Bool) async throws {
        status = enabled ? .enabled : .notRegistered
    }

    func start(restart: Bool) async throws {
        guard status == .enabled else { throw ServiceError("Background permission required") }
        if children.last?.isRunning == true { return }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["VOICEBOX_TEST_PYTHON"]!)
        child.arguments = ["-u", "-m", "voicebox_backend.server", "--port", "0"]
        var environment = ProcessInfo.processInfo.environment
        environment["VOICEBOX_BACKGROUND_SERVICE"] = "1"
        environment.removeValue(forKey: "VOICEBOX_PARENT_PID")
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        children.append(child)
        starts += 1
    }

    func terminate() async throws {
        if let child = children.last, child.isRunning { kill(child.processIdentifier, SIGKILL) }
    }

    func cleanup() {
        for child in children where child.isRunning {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
        }
    }
}

@main
struct ServiceLifecycleCheck {
    @MainActor
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ServiceError(message) }
    }

    @MainActor
    static func run() async throws {
        let testPython = ProcessInfo.processInfo.environment["VOICEBOX_TEST_PYTHON"]!
        try FileManager.default.createDirectory(at: AppPaths.python.deletingLastPathComponent(), withIntermediateDirectories: true)
        let wrapper = "#!/bin/bash\nexec '" + testPython.replacingOccurrences(of: "'", with: "'\\''") + "' \"$@\"\n"
        try wrapper.write(to: AppPaths.python, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: AppPaths.python.path)
        let login = TestLoginService()
        defer { login.cleanup() }
        try Data().write(to: AppPaths.incompleteSetup)
        let interrupted = BackendManager(loginService: login)
        await interrupted.start()
        try expect(!interrupted.isInstalled && interrupted.status == .notInstalled,
                   "Partial environment must not start after interrupted setup")
        try FileManager.default.removeItem(at: AppPaths.incompleteSetup)
        let manager = BackendManager(loginService: login)
        defer { manager.terminateSynchronously() }

        await manager.start()
        try expect(manager.status.isReady && !manager.isBackgroundService, "Foreground service did not start: \(manager.status)")
        let foreground = ServiceRuntime.read()
        try expect(foreground != nil && foreground?.instanceId == manager.health?.instanceId
                   && foreground?.port == manager.port, "Startup connected to a different service")
        try await manager.setStartsAtLogin(true)
        try expect(manager.status.isReady && manager.isBackgroundService && manager.startsAtLogin, "Enabling login did not switch to background: \(manager.status)")
        try expect(login.starts == 1, "Unexpected background launch count")
        let firstRuntime = ServiceRuntime.read()!
        manager.terminateSynchronously()
        let afterQuit = try await manager.api.health()
        try expect(afterQuit.instanceId == firstRuntime.instanceId, "App quit stopped the background service")
        let descriptorsBefore = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        for _ in 0..<30 {
            var connection: BackendManager? = BackendManager(loginService: login)
            await connection!.connectOnLaunch()
            let weakConnection = WeakBackend(connection)
            connection = nil
            try expect(weakConnection.value == nil, "Service monitor retained a discarded connection")
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        let descriptorsAfter = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        try expect(descriptorsAfter <= descriptorsBefore + 8, "Repeated service connections leaked file descriptors")

        let reopened = BackendManager(loginService: login)
        defer { reopened.terminateSynchronously() }
        await reopened.connectOnLaunch()
        try expect(reopened.status.isReady && reopened.isBackgroundService, "Reopened app did not attach")
        try expect(ServiceRuntime.read()?.pid == firstRuntime.pid && login.starts == 1, "Reopened app started a duplicate")
        await reopened.restart()
        try expect(reopened.status.isReady && reopened.isBackgroundService && login.starts == 2, "Background restart failed: \(reopened.status)")
        try expect(ServiceRuntime.read()?.instanceId != firstRuntime.instanceId, "Restart reused old service")
        await reopened.stop()
        try expect(reopened.status == .stopped && reopened.startsAtLogin, "Stop changed login preference")
        try expect(ServiceRuntime.read() == nil, "Stop left a live service descriptor")
        await reopened.start()
        try expect(reopened.status.isReady && login.starts == 3, "Explicit start after stop failed")
        try await reopened.setStartsAtLogin(false)
        try expect(reopened.status.isReady && !reopened.isBackgroundService && !reopened.startsAtLogin, "Disabling login did not restore foreground ownership")
        await reopened.stop()
        try expect(reopened.status == .stopped, "Foreground stop failed")
        login.status = .requiresApproval
        reopened.refreshLoginStatus()
        await reopened.start()
        try expect(reopened.loginNeedsApproval && !reopened.status.isReady && login.starts == 3, "Missing approval spawned a duplicate foreground service")
        login.status = .enabled
        reopened.refreshLoginStatus()
        let startup = Task { await reopened.start() }
        while login.starts < 4 { try await Task.sleep(nanoseconds: 10_000_000) }
        await reopened.stop()
        await startup.value
        let deadline = Date().addingTimeInterval(2)
        while login.children.last?.isRunning == true, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try expect(reopened.status == .stopped && login.children.last?.isRunning == false, "Stop during startup left a background process")
        let permissions = try FileManager.default.attributesOfItem(atPath: AppPaths.serviceSettings.path)[.posixPermissions] as? Int
        try expect(permissions == 0o600, "Service settings are not private to the user")
        var transient: BackendManager? = BackendManager()
        await transient!.start()
        try expect(transient!.status.isReady, "Transient foreground service did not start")
        let transientPID = ServiceRuntime.read()!.pid
        let weakTransient = WeakBackend(transient)
        transient = nil
        try expect(weakTransient.value == nil, "Foreground service manager did not deallocate")
        let releaseDeadline = Date().addingTimeInterval(4)
        while kill(transientPID, 0) == 0, Date() < releaseDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try expect(kill(transientPID, 0) != 0, "Discarding a manager left an app-owned process alive")
        print("PASS: 30 service reconnects release managers and descriptors; discarded foreground manager stops its process")
        print("PASS: enable login, keep background service on quit, reconnect without duplication, restart, stop/start, disable login, approval handling, stop during startup")
    }

    static func main() async {
        do { try await run() }
        catch {
            print("FAIL: \(error.localizedDescription)")
            exit(1)
        }
    }
}
