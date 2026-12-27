import Darwin
import Foundation
import ServiceManagement

@MainActor
protocol LoginServiceControlling {
    var isAvailable: Bool { get }
    var status: SMAppService.Status { get }
    func setEnabled(_ enabled: Bool) async throws
    func start(restart: Bool) async throws
    func terminate() async throws
}

/// The bundled per-user agent runs independently of the app and follows app relocations.
@MainActor
final class LoginService: LoginServiceControlling {
    static let label = "com.voicebox.local-service"
    static let plistName = label + ".plist"
    private var service: SMAppService { .agent(plistName: Self.plistName) }

    var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && FileManager.default.fileExists(atPath: Bundle.main.bundleURL
                .appendingPathComponent("Contents/Library/LaunchAgents/\(Self.plistName)").path)
    }

    var status: SMAppService.Status { isAvailable ? service.status : .notRegistered }

    func setEnabled(_ enabled: Bool) async throws {
        guard isAvailable else {
            throw ServiceError("Login startup is available in the built VoiceBox.app. Build and open the app bundle to enable it.")
        }
        if enabled {
            if status != .enabled && status != .requiresApproval {
                do { try service.register() }
                catch {
                    if status != .requiresApproval { throw error }
                }
            }
        } else if status != .notRegistered {
            try await service.unregister()
        }
    }

    func start(restart: Bool) async throws {
        guard status == .enabled else {
            throw ServiceError("Allow VoiceBox to run in the background in System Settings → General → Login Items, or turn off login startup in VoiceBox.")
        }
        var arguments = ["kickstart"]
        if restart { arguments.append("-k") }
        arguments.append("gui/\(getuid())/\(Self.label)")
        try await Self.launchctl(arguments)
    }

    func terminate() async throws {
        try await Self.launchctl(["kill", "SIGKILL", "gui/\(getuid())/\(Self.label)"])
    }

    private static func launchctl(_ arguments: [String]) async throws {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let detail = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw ServiceError("Couldn't control the background service: \(detail)")
            }
        }.value
    }
}

struct ServiceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ServiceRuntime: Decodable {
    let port: Int
    let pid: Int32
    let instanceId: String
    let background: Bool

    static func read() -> ServiceRuntime? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let data = try? Data(contentsOf: AppPaths.serviceRuntime),
              let runtime = try? decoder.decode(Self.self, from: data),
              (1...65535).contains(runtime.port), runtime.pid > 0 else { return nil }
        return runtime
    }

    static func writeSettings() throws {
        let data = try JSONSerialization.data(withJSONObject: ["hf_token": AppSettings.hfToken as Any? ?? NSNull()])
        let temporary = AppPaths.appSupport.appendingPathComponent(".service-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                            attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, AppPaths.serviceSettings.path) == 0 else {
            throw ServiceError("Couldn't save the local service configuration.")
        }
    }
}
