import Foundation
import Testing

private struct ProbeFailure: Error { let output: String }

/// Compile the production implementation into an isolated executable so an
/// Objective-C exception or SIGPIPE regression cannot terminate swift-testing.
private func runProbe(source: String, main: String) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ears-crash-probe-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let implementation = root.appendingPathComponent("Implementation.swift")
    let entry = root.appendingPathComponent("Probe.swift")
    try source.write(to: implementation, atomically: true, encoding: .utf8)
    try main.write(to: entry, atomically: true, encoding: .utf8)
    let binary = root.appendingPathComponent("probe")
    let log = root.appendingPathComponent("output.log")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let output = try FileHandle(forWritingTo: log)
    defer { try? output.close() }
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compiler.arguments = ["swiftc", "-swift-version", "6", "-parse-as-library", implementation.path, entry.path, "-o", binary.path]
    compiler.standardOutput = output
    compiler.standardError = output
    try compiler.run()
    compiler.waitUntilExit()
    guard compiler.terminationStatus == 0 else {
        throw ProbeFailure(output: try String(contentsOf: log, encoding: .utf8))
    }
    let process = Process()
    process.executableURL = binary
    process.standardOutput = output
    process.standardError = output
    var environment = ProcessInfo.processInfo.environment
    let temp = root.appendingPathComponent("tmp")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    environment["TMPDIR"] = temp.path + "/"
    process.environment = environment
    try process.run()
    // A broken cancellation path must fail this test instead of hanging CI.
    let deadline = Date().addingTimeInterval(15)
    while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    if process.isRunning { process.terminate() }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw ProbeFailure(output: "Exit \(process.terminationStatus): " + (try String(contentsOf: log, encoding: .utf8)))
    }
}

private var repositoryRoot: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

@Test func clipboardSnapshotDoesNotRaiseObjectiveCCopyingException() throws {
    let source = try String(contentsOf: repositoryRoot.appendingPathComponent("Sources/Ears/ClipboardSnapshot.swift"), encoding: .utf8)
    try runProbe(source: source, main: """
    import AppKit
    @main struct Probe {
        @MainActor static func main() {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let item = NSPasteboardItem()
            item.setString("original", forType: .string)
            board.writeObjects([item])
            let saved = ClipboardSnapshot(pasteboard: board)
            board.clearContents()
            board.setString("temporary", forType: .string)
            saved.restore(to: board, ifUnchanged: board.changeCount)
            precondition(board.string(forType: .string) == "original")
        }
    }
    """)
}

@Test func coachingPipeClosureTimeoutAndCancellationDoNotKillHost() throws {
    let source = try String(contentsOf: repositoryRoot.appendingPathComponent("Sources/Ears/CoachingService.swift"), encoding: .utf8)
    let start = try #require(source.range(of: "struct CoachingProcessInvocation:"))
    let end = try #require(source.range(of: "struct ClaudeCodeCoachingProvider:"))
    let implementation = "import Foundation\nimport Darwin\n" + source[start.lowerBound..<end.lowerBound]
    try runProbe(source: implementation, main: """
    import Foundation
    @main struct Probe {
        static func main() async throws {
            let runner = FoundationCoachingProcessRunner()
            let payload = Data(repeating: 65, count: 1_000_000)
            let closed = CoachingProcessInvocation(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], standardInput: payload, timeout: .seconds(2), maximumOutputBytes: 2_000_000)
            do {
                _ = try await runner.run(closed)
                fatalError("Expected recoverable closed-input failure")
            } catch CoachingProcessError.inputClosed { }
            let echo = CoachingProcessInvocation(executableURL: URL(fileURLWithPath: "/bin/cat"), arguments: [], standardInput: payload, timeout: .seconds(2), maximumOutputBytes: 2_000_000)
            let result = try await runner.run(echo)
            precondition(result.standardOutput == payload && result.exitCode == 0)
            let slow = CoachingProcessInvocation(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 30"], standardInput: payload, timeout: .milliseconds(150), maximumOutputBytes: 100)
            do { _ = try await runner.run(slow); fatalError("Expected timeout") }
            catch CoachingProcessError.timedOut { }
            let cancelled = Task { try await runner.run(slow) }
            try await Task.sleep(for: .milliseconds(30))
            cancelled.cancel()
            do { _ = try await cancelled.value; fatalError("Expected cancellation") }
            catch { }
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            precondition(!leftovers.contains { $0.hasPrefix("Ears-Coaching-") })
        }
    }
    """)
}
