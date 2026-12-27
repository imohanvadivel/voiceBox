import Darwin
import Foundation

// A signed native entry point for SMAppService. Replace this process with the
// bundled launcher, which then execs Python, preserving launchd's service PID.
let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
let launcher = executable.deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/run_service.sh")
let arguments = ["/bin/bash", launcher.path]
let pointers = arguments.map { strdup($0) } + [nil]
defer { pointers.forEach { free($0) } }
let result = pointers.withUnsafeBufferPointer { execv("/bin/bash", $0.baseAddress!) }
if result == -1 {
    fputs("VoiceBox couldn't launch the local service: \(String(cString: strerror(errno)))\n", stderr)
    exit(1)
}
