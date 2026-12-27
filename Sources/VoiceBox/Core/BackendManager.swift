import AppKit
import Combine
import Darwin
import Foundation
import ServiceManagement

/// Lifecycle state of the local Python engine.
enum BackendStatus: Equatable, Sendable {
    /// No Python environment yet — show SetupView.
    case notInstalled
    /// Setup script is running; `log` is the most recent output line.
    case installing(log: String)
    /// Process launched, waiting for /health.
    case starting
    case ready
    case failed(String)
    /// Installed but intentionally not running (e.g. "launch on start" disabled or user stopped it).
    case stopped

    var isReady: Bool { self == .ready }

    var isBusy: Bool {
        switch self {
        case .starting, .installing: return true
        default: return false
        }
    }

    var label: String {
        switch self {
        case .notInstalled: return "Not installed"
        case .installing: return "Installing…"
        case .starting: return "Starting…"
        case .ready: return "Service ready"
        case .failed: return "Service error"
        case .stopped: return "Service stopped"
        }
    }
}

/// Locates, installs, launches and supervises the Python backend process.
@MainActor
final class BackendManager: ObservableObject {
    static let defaultPort = 47860

    @Published private(set) var status: BackendStatus
    @Published private(set) var port: Int?
    @Published private(set) var health: HealthInfo?
    /// Full streamed output of the most recent `runSetup()` invocation.
    @Published private(set) var setupLog: [String] = []
    @Published private(set) var isSettingUp = false
    @Published private(set) var startsAtLogin = false
    @Published private(set) var loginNeedsApproval = false
    @Published private(set) var isBackgroundService = false
    @Published private(set) var isUpdatingLogin = false

    let api: APIClient

    private let loginService: any LoginServiceControlling
    private var process: Process?
    private var connectedInstanceID: String?
    private var monitorTask: Task<Void, Never>?
    private var setupProcess: Process?
    private var logHandle: FileHandle?
    private var recentOutput: [String] = []
    private var intentionalStop = false
    private var setupPartial = ""
    private var startTask: Task<Void, Never>?
    /// Bumped for every launch so a superseded start task can't clear a newer one.
    private var startGeneration = 0
    private var terminationObserver: NSObjectProtocol?

    init(api: APIClient = APIClient(), loginService: (any LoginServiceControlling)? = nil) {
        self.api = api
        self.loginService = loginService ?? LoginService()
        self.status = FileManager.default.isExecutableFile(atPath: AppPaths.python.path) ? .stopped : .notInstalled
        refreshLoginStatus()
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.terminateSynchronously() }
        }
    }

    deinit {
        startTask?.cancel()
        monitorTask?.cancel()
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        // App-owned children must not outlive a discarded manager. Login services
        // have no Process here and deliberately keep running independently.
        for child in [process, setupProcess].compactMap({ $0 }) {
            child.terminationHandler = nil
            (child.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            (child.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            if child.isRunning {
                Self.signalProcessGroup(of: child, SIGTERM)
                Task.detached {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if child.isRunning { Self.killProcessGroup(of: child) }
                }
            }
        }
        try? logHandle?.close()
    }

    // MARK: - Discovery

    /// Python environment exists.
    var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: AppPaths.python.path) }

    var logFileURL: URL { AppPaths.backendLog }

    /// Backend source directory: env `VOICEBOX_BACKEND_DIR` → bundle Resources/backend → walk up from executable.
    lazy var backendDirectory: URL? = Self.locateBackendDirectory()

    nonisolated static func locateBackendDirectory() -> URL? {
        let fm = FileManager.default
        func valid(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.appendingPathComponent("voicebox_backend").path)
        }
        if let env = ProcessInfo.processInfo.environment["VOICEBOX_BACKEND_DIR"], !env.isEmpty {
            let url = URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
            if valid(url) { return url }
        }
        if let resources = Bundle.main.resourceURL?.appendingPathComponent("backend"), valid(resources) {
            return resources
        }
        var candidates: [URL] = []
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() { candidates.append(exe) }
        candidates.append(URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath())
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("x"))
        for start in candidates {
            var dir = start.deletingLastPathComponent()
            for _ in 0..<10 {
                let candidate = dir.appendingPathComponent("backend")
                if valid(candidate) { return candidate.standardizedFileURL }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        #if DEBUG
        // Xcode runs the binary from DerivedData, so fall back to the repo this file was compiled from.
        let repoBackend = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // Core
            .deletingLastPathComponent()  // VoiceBox
            .deletingLastPathComponent()  // Sources
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("backend")
        if valid(repoBackend) { return repoBackend.standardizedFileURL }
        #endif
        return nil
    }

    // MARK: - Login service

    var canStartAtLogin: Bool { loginService.isAvailable && isInstalled }

    func refreshLoginStatus() {
        startsAtLogin = loginService.status == .enabled || loginService.status == .requiresApproval
        loginNeedsApproval = loginService.status == .requiresApproval
    }

    func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    /// Discover the independent service even when launch-on-open is disabled.
    func connectOnLaunch() async {
        refreshLoginStatus()
        if await connectToRunningService() { return }
        if AppSettings.launchBackendOnStart || startsAtLogin { await start() }
    }

    func setStartsAtLogin(_ enabled: Bool) async throws {
        guard !isUpdatingLogin else { return }
        isUpdatingLogin = true
        defer { isUpdatingLogin = false; refreshLoginStatus() }
        let wasRunning = status.isReady || status == .starting
        if enabled {
            try ServiceRuntime.writeSettings()
            await stop()
            guard status == .stopped else {
                throw ServiceError("Stop the current service before enabling login startup.")
            }
            do {
                try await loginService.setEnabled(true)
                refreshLoginStatus()
                await start()
            } catch {
                refreshLoginStatus()
                if wasRunning && !startsAtLogin { await start() }
                throw error
            }
        } else {
            await stop()
            guard status == .stopped || status == .notInstalled else {
                throw ServiceError("Stop the current service before disabling login startup.")
            }
            try await loginService.setEnabled(false)
            refreshLoginStatus()
            if wasRunning { await start() }
        }
    }

    // MARK: - Lifecycle

    /// Starts the backend if installed and not already running/starting.
    func startIfNeeded() {
        guard isInstalled else { status = .notInstalled; return }
        if status.isReady || process?.isRunning == true || startTask != nil { return }
        status = .starting
        startGeneration += 1
        let generation = startGeneration
        startTask = Task { [weak self] in
            await self?.launch()
            guard let self, self.startGeneration == generation else { return }
            self.startTask = nil
        }
    }

    /// Starts the backend and waits until it is ready or failed.
    func start() async {
        startIfNeeded()
        await startTask?.value
    }

    func restart() async {
        await stop()
        guard status == .stopped || status == .notInstalled else { return }
        await start()
    }

    func stop() async {
        let wasStarting = status == .starting
        let pendingStart = startTask
        pendingStart?.cancel()
        startTask = nil
        startGeneration += 1
        await pendingStart?.value
        monitorTask?.cancel()
        monitorTask = nil
        if process == nil, startsAtLogin, !isBackgroundService {
            _ = await connectToRunningService()
            monitorTask?.cancel()
            monitorTask = nil
            if wasStarting, !isBackgroundService {
                // A helper may still be importing Python before publishing discovery.
                // Stop the registered job even though its HTTP address isn't ready yet.
                do { try await loginService.terminate() }
                catch { status = .failed(error.localizedDescription); return }
            }
        }
        if process == nil, let runtime = ServiceRuntime.read(), runtime.instanceId == connectedInstanceID {
            intentionalStop = true
            await api.shutdown()
            let deadline = Date().addingTimeInterval(5)
            while Self.isRunning(runtime), Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if Self.isRunning(runtime) {
                do {
                    guard runtime.background else {
                        throw ServiceError("The service is still shutting down. Try again in a moment.")
                    }
                    try await loginService.terminate()
                    let killDeadline = Date().addingTimeInterval(2)
                    while Self.isRunning(runtime), Date() < killDeadline {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    guard !Self.isRunning(runtime) else {
                        throw ServiceError("The background service couldn't be stopped. Check Login Items in System Settings.")
                    }
                }
                catch { status = .failed(error.localizedDescription); return }
            }
            cleanupProcess()
            status = isInstalled ? .stopped : .notInstalled
            return
        }
        guard let proc = process, proc.isRunning else { cleanupProcess(); status = isInstalled ? .stopped : .notInstalled; return }
        intentionalStop = true
        await api.shutdown()
        for _ in 0..<20 where proc.isRunning {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if proc.isRunning { proc.terminate() }
        for _ in 0..<20 where proc.isRunning {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if proc.isRunning { Self.killProcessGroup(of: proc) }
        cleanupProcess()
        status = isInstalled ? .stopped : .notInstalled
    }

    private func launch() async {
        if await connectToRunningService() { return }
        guard !Task.isCancelled else { return }
        refreshLoginStatus()
        if startsAtLogin {
            status = .starting
            do {
                try ServiceRuntime.writeSettings()
                try await loginService.start(restart: false)
                let deadline = Date().addingTimeInterval(60)
                while Date() < deadline {
                    guard !Task.isCancelled else { return }
                    if await connectToRunningService() { return }
                    try await Task.sleep(nanoseconds: 300_000_000)
                }
                throw ServiceError("The Local LLM Service didn't start within 60 seconds. See the service log for details.")
            } catch is CancellationError { return }
            catch { status = .failed(error.localizedDescription) }
            return
        }
        guard let backendDir = backendDirectory else {
            status = .failed("Couldn't find the service files inside VoiceBox. Reinstall the app (developers: set VOICEBOX_BACKEND_DIR).")
            return
        }
        status = .starting
        health = nil
        recentOutput = []
        intentionalStop = false

        let chosenPort = Self.findFreePort(preferred: Self.defaultPort)
        port = chosenPort
        api.baseURL = URL(string: "http://127.0.0.1:\(chosenPort)")

        AppPaths.ensureDirectory(AppPaths.hfCache)
        openLog()
        writeLog("\n===== VoiceBox backend starting \(Date()) on port \(chosenPort) =====\n")

        let proc = Process()
        proc.executableURL = AppPaths.python
        proc.arguments = ["-u", "-m", "voicebox_backend.server", "--port", String(chosenPort)]
        proc.currentDirectoryURL = backendDir
        proc.environment = Self.backendEnvironment(backendDir: backendDir)

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        for pipe in [outPipe, errPipe] {
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { handle.readabilityHandler = nil; return }
                let text = String(decoding: data, as: UTF8.self)
                Task { @MainActor in self?.handleOutput(text) }
            }
        }

        proc.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            Task { @MainActor in self?.handleTermination(of: p, code: code) }
        }

        do {
            try proc.run()
        } catch {
            status = .failed("Couldn't launch the local LLM service: \(error.localizedDescription)")
            return
        }
        process = proc

        // Wait for either the READY line or a successful /health, up to 60s.
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if Task.isCancelled { return }
            guard proc.isRunning else { return } // termination handler reports failure
            if let info = try? await api.health(timeout: 1.5), info.status == "ok" {
                health = info
                status = .ready
                connectedInstanceID = info.instanceId
                startMonitoring()
                writeLog("===== backend ready (device: \(info.device ?? "?")) =====\n")
                return
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        status = .failed("The service didn't start within 60 seconds. Choose Local LLM Service → Show Service Log for details.")
        // Keep this message instead of the generic "exited unexpectedly" from the termination handler.
        intentionalStop = true
        proc.terminate()
    }

    private func handleOutput(_ text: String) {
        writeLog(text)
        for line in text.split(whereSeparator: \.isNewline) {
            let s = String(line)
            recentOutput.append(s)
            if recentOutput.count > 40 { recentOutput.removeFirst(recentOutput.count - 40) }
            if s.contains("VOICEBOX_READY"), status == .starting {
                // Health poll will confirm promptly; kick one now for snappier startup.
                Task { [weak self] in
                    guard let self, let info = try? await self.api.health(timeout: 2), info.status == "ok" else { return }
                    if self.status == .starting {
                        self.health = info
                        self.connectedInstanceID = info.instanceId
                        self.status = .ready
                        self.startMonitoring()
                    }
                }
            }
        }
    }

    private func handleTermination(of proc: Process, code: Int32) {
        guard proc === process else { return }
        writeLog("===== backend exited with code \(code) =====\n")
        let wasIntentional = intentionalStop
        cleanupProcess()
        if wasIntentional { return }
        let tail = recentOutput.suffix(6).joined(separator: "\n")
        status = .failed(tail.isEmpty ? "The service exited unexpectedly (code \(code))."
                                      : "The service exited unexpectedly (code \(code)):\n\(tail)")
    }

    /// Verify discovery against /health; never adopt a different server on a reused port.
    @discardableResult
    private func connectToRunningService() async -> Bool {
        guard let runtime = ServiceRuntime.read() else { return false }
        let discoveredAPI = APIClient(baseURL: URL(string: "http://127.0.0.1:\(runtime.port)"))
        guard let info = try? await discoveredAPI.health(timeout: 1.5),
              !Task.isCancelled, info.status == "ok", info.instanceId == runtime.instanceId,
              info.background == runtime.background else { return false }
        port = runtime.port
        api.baseURL = discoveredAPI.baseURL
        health = info
        connectedInstanceID = runtime.instanceId
        isBackgroundService = runtime.background
        status = .ready
        startMonitoring()
        return true
    }

    /// Watches an independent (login) service without polling: a kqueue process-exit source
    /// wakes us only when its process ends. App-owned children use their termination handler.
    private func startMonitoring() {
        monitorTask?.cancel()
        guard process == nil, let pid = ServiceRuntime.read()?.pid, pid > 0 else { return }
        monitorTask = Task { [weak self] in
            await Self.waitForExit(pid: pid)
            guard !Task.isCancelled, let self, self.status.isReady else { return }
            await self.verifyIndependentService()
        }
    }

    /// One health check of an independent service (on exit or when the app becomes active).
    func verifyConnection() {
        guard status.isReady, process == nil else { return }
        Task { await verifyIndependentService() }
    }

    private func verifyIndependentService() async {
        let info = try? await api.health(timeout: 2)
        if let info, info.instanceId == connectedInstanceID {
            health = info
            return
        }
        status = .starting
        if await connectToRunningService() { return }
        cleanupProcess()
        status = .failed("The Local LLM Service disconnected. Start it again from the Local LLM Service menu.")
    }

    /// Suspends until process `pid` exits (or the task is cancelled).
    nonisolated private static func waitForExit(pid: pid_t) async {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit,
                                                      queue: .global(qos: .utility))
        let once = ResumeOnce()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                once.set(continuation)
                source.setEventHandler { once.resume() }
                source.setCancelHandler { once.resume() }
                source.resume()
                // Exited before the source was armed.
                if kill(pid, 0) != 0 && errno == ESRCH { once.resume() }
            }
        } onCancel: {
            source.cancel()
        }
        source.cancel()
    }

    private static func isRunning(_ runtime: ServiceRuntime) -> Bool {
        // A replaced descriptor belongs to a new instance; don't wait on a reused PID.
        if let current = ServiceRuntime.read(), current.instanceId != runtime.instanceId { return false }
        return kill(runtime.pid, 0) == 0 || errno == EPERM
    }

    private func cleanupProcess() {
        monitorTask?.cancel()
        monitorTask = nil
        if let proc = process {
            (proc.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            (proc.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        }
        process = nil
        connectedInstanceID = nil
        isBackgroundService = false
        api.baseURL = nil
        port = nil
        health = nil
        logHandle?.synchronizeFile()
    }

    /// Called on app quit: must finish synchronously.
    func terminateSynchronously() {
        monitorTask?.cancel()
        startTask?.cancel()
        if let setup = setupProcess, setup.isRunning {
            // bash + uv/pip children: signal the whole group or the installers keep running.
            Self.signalProcessGroup(of: setup, SIGTERM)
        }
        defer { try? logHandle?.close() }
        guard let proc = process, proc.isRunning else { return }
        intentionalStop = true
        proc.terminate()
        let deadline = Date().addingTimeInterval(1.5)
        while proc.isRunning && Date() < deadline { usleep(50_000) }
        // SIGKILL the group so a download child (`python -m voicebox_backend.downloads`) dies too.
        if proc.isRunning { Self.killProcessGroup(of: proc) }
    }

    // MARK: - Setup

    /// Runs `backend/setup_env.sh <venv>` streaming output into `setupLog` and `status`.
    /// Returns true on success. On success the backend is started automatically.
    @discardableResult
    func runSetup() async -> Bool {
        guard !isSettingUp else { return false }
        guard let backendDir = backendDirectory else {
            status = .failed("Couldn't find the service files inside VoiceBox. Reinstall the app.")
            return false
        }
        let script = backendDir.appendingPathComponent("setup_env.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            status = .failed("Setup script is missing at \(script.path).")
            return false
        }
        if process?.isRunning == true || isBackgroundService { await stop() }

        isSettingUp = true
        setupLog = []
        status = .installing(log: "Preparing…")
        openLog()
        writeLog("\n===== setup started \(Date()) =====\n")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [script.path, AppPaths.venv.path]
        proc.currentDirectoryURL = backendDir
        proc.environment = Self.backendEnvironment(backendDir: backendDir)
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice

        setupPartial = ""
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor in
                guard let self else { return }
                self.writeLog(text)
                self.setupPartial += text
                // Treat \r (progress bars) as line breaks too.
                let normalized = self.setupPartial.replacingOccurrences(of: "\r", with: "\n")
                var lines = normalized.components(separatedBy: "\n")
                self.setupPartial = lines.removeLast()
                let cleaned = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard !cleaned.isEmpty else { return }
                self.setupLog.append(contentsOf: cleaned)
                if self.setupLog.count > 2000 { self.setupLog.removeFirst(self.setupLog.count - 2000) }
                if case .installing = self.status, let last = cleaned.last {
                    self.status = .installing(log: last)
                }
            }
        }

        let exitCode: Int32 = await withCheckedContinuation { continuation in
            proc.terminationHandler = { p in continuation.resume(returning: p.terminationStatus) }
            do {
                try proc.run()
                self.setupProcess = proc
            } catch {
                proc.terminationHandler = nil
                Task { @MainActor in self.setupLog.append("Failed to run setup: \(error.localizedDescription)") }
                continuation.resume(returning: -1)
            }
        }
        // Let any trailing output drain.
        try? await Task.sleep(nanoseconds: 200_000_000)
        pipe.fileHandleForReading.readabilityHandler = nil
        if !setupPartial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { setupLog.append(setupPartial) }
        setupProcess = nil
        isSettingUp = false
        writeLog("===== setup finished with code \(exitCode) =====\n")

        if exitCode == 0 && isInstalled {
            setupLog.append("Environment ready. Starting service…")
            status = .stopped
            await start()
            return true
        } else {
            status = .failed(exitCode == 15 || exitCode == 143
                             ? "Setup was cancelled."
                             : "Setup failed (exit code \(exitCode)). See the log for details.")
            if !isInstalled { setupLogFailureHint() }
            return false
        }
    }

    func cancelSetup() {
        guard let setup = setupProcess, setup.isRunning else { return }
        // Terminating only bash would orphan the running `uv pip install`; signal the whole group.
        Self.signalProcessGroup(of: setup, SIGTERM)
    }

    /// `Process` spawns each child as the leader of its own process group, so `-pid` addresses it
    /// together with everything it started.
    nonisolated private static func signalProcessGroup(of proc: Process, _ sig: Int32) {
        let pid = proc.processIdentifier
        guard pid > 0 else { return }
        if getpgid(pid) == pid {
            kill(-pid, sig)
        } else {
            kill(pid, sig)
        }
    }

    nonisolated private static func killProcessGroup(of proc: Process) {
        signalProcessGroup(of: proc, SIGKILL)
    }

    /// Removes the Python environment (used for "Reinstall service").
    func removeEnvironment() async throws {
        await stop()
        guard status == .stopped || status == .notInstalled else {
            throw ServiceError("The service must be stopped before reinstalling its environment.")
        }
        if FileManager.default.fileExists(atPath: AppPaths.venv.path) {
            try FileManager.default.removeItem(at: AppPaths.venv)
        }
        status = .notInstalled
    }

    private func setupLogFailureHint() {
        setupLog.append("Tip: setup needs an internet connection and installs Python 3.12 via uv.")
    }

    // MARK: - Helpers

    private static func backendEnvironment(backendDir: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.cargo/bin"]
        let existing = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (extraPaths + [existing]).joined(separator: ":")
        env["HF_HOME"] = AppPaths.hfCache.path
        env["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
        env["TOKENIZERS_PARALLELISM"] = "false"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONPATH"] = backendDir.path
        env["PYTHONPYCACHEPREFIX"] = AppPaths.pycache.path
        env["VOICEBOX_APP_SUPPORT"] = AppPaths.appSupport.path
        // Lets the backend exit on its own if the app dies without a clean quit.
        env["VOICEBOX_PARENT_PID"] = String(getpid())
        env.removeValue(forKey: "VOICEBOX_BACKGROUND_SERVICE")
        // Xcode's Metal API Validation (MTL_DEBUG_LAYER etc.) is inherited and makes PyTorch MPS kernels abort.
        for key in env.keys where key.hasPrefix("MTL_") || key.hasPrefix("METAL_") {
            env.removeValue(forKey: key)
        }
        env.removeValue(forKey: "PYTHONHOME")
        env.removeValue(forKey: "VIRTUAL_ENV")
        if let token = AppSettings.hfToken {
            env["HF_TOKEN"] = token
        } else {
            env.removeValue(forKey: "HF_TOKEN")
        }
        return env
    }

    private func openLog() {
        guard logHandle == nil else { return }
        let url = AppPaths.backendLog
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        } else if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? Int64, size > 10_000_000 {
            // Rotate oversized logs.
            try? FileManager.default.removeItem(at: url)
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        logHandle = try? FileHandle(forWritingTo: url)
        _ = try? logHandle?.seekToEnd()
    }

    private func writeLog(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        try? logHandle?.write(contentsOf: data)
    }

    /// Returns `preferred` if it can be bound on 127.0.0.1, else an OS-assigned free port.
    nonisolated static func findFreePort(preferred: Int) -> Int {
        if canBind(port: preferred) { return preferred }
        for candidate in (preferred + 1)...(preferred + 20) where canBind(port: candidate) { return candidate }
        return osAssignedPort() ?? preferred
    }

    private nonisolated static func makeAddress(port: Int) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return addr
    }

    private nonisolated static func canBind(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = makeAddress(port: port)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private nonisolated static func osAssignedPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = makeAddress(port: 0)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard ok == 0 else { return nil }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}

/// Resumes a continuation exactly once, even if `resume()` races `set(_:)`.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumed = false

    func set(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if resumed {
            lock.unlock()
            continuation.resume()
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume() {
        lock.lock()
        guard !resumed else { lock.unlock(); return }
        resumed = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}
