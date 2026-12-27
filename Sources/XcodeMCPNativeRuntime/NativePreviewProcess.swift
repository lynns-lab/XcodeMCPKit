import Foundation
import Darwin
import Synchronization

@MainActor
final class NativePreviewProcess {
    nonisolated struct TerminationFailure: Error, CustomStringConvertible {
        let process: Process
        let executable: String
        let errnoValue: Int32

        var processIdentifier: Int32 { process.processIdentifier }

        var description: String {
            let failure = NSError(domain: NSPOSIXErrorDomain, code: Int(errnoValue))
            return "Could not send SIGKILL to \(executable) (PID \(processIdentifier)): \(failure); the process may still be running"
        }
    }

    let developerDirectory: URL
    private let environment: [String: String]
    private let artifacts: URL
    private let sendSignal: @Sendable (Int32, Int32) -> Int32

    init(installation: NativeXcodeInstallation, artifacts: URL,
         baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
         sendSignal: @escaping @Sendable (Int32, Int32) -> Int32 = { kill($0, $1) }) {
        var environment = baseEnvironment
        // Child tools and Simulator apps use their SDK libraries, rather than
        // the framework search paths needed by this macOS native host.
        for key in environment.keys where key.hasPrefix("DYLD_") || key.hasPrefix("SIMCTL_CHILD_") {
            environment[key] = nil
        }
        developerDirectory = installation.developerDirectory
        environment["DEVELOPER_DIR"] = developerDirectory.path
        self.environment = environment
        self.artifacts = artifacts
        self.sendSignal = sendSignal
    }

    func run(_ executable: String, _ arguments: [String], environment launchEnvironment: [String: String] = [:],
             directory: URL? = nil, outputLog: URL? = nil, errorLog: URL? = nil,
             retainingLargeLogsIn destination: URL? = nil) async throws -> String {
        try Task.checkCancellation()
        let logURL = outputLog ?? artifacts.appendingPathComponent("process-\(UUID().uuidString).log")
        try Data().write(to: logURL)
        let errorURL = errorLog ?? logURL.appendingPathExtension("stderr")
        try Data().write(to: errorURL)
        let output = try FileHandle(forWritingTo: logURL)
        let errors = try FileHandle(forWritingTo: errorURL)
        defer { try? output.close() }
        defer { try? errors.close() }
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment.merging(launchEnvironment, uniquingKeysWith: { _, new in new })
        // The host's stdin carries MCP requests, including cancellation.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        let sendSignal = sendSignal
        let cancellation = Mutex((cancelled: false, continuation: Optional<CheckedContinuation<Int32, any Error>>.none))
        let status: Int32 = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { [process] completed in
                    defer { process.terminationHandler = nil }
                    let pending = cancellation.withLock { state in
                        let pending = state.continuation
                        state.continuation = nil
                        return pending
                    }
                    pending?.resume(returning: completed.terminationStatus)
                }
                do {
                    try cancellation.withLock { state in
                        state.continuation = continuation
                        guard !state.cancelled else { throw CancellationError() }
                        try process.run()
                    }
                }
                catch {
                    process.terminationHandler = nil
                    let pending = cancellation.withLock { state in
                        let pending = state.continuation
                        state.continuation = nil
                        return pending
                    }
                    pending?.resume(throwing: error)
                }
            }
        } onCancel: {
            let running = cancellation.withLock { state in
                state.cancelled = true
                return process.isRunning
            }
            if running {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    let pending = cancellation.withLock { state -> (CheckedContinuation<Int32, any Error>, TerminationFailure)? in
                        guard process.isRunning, sendSignal(process.processIdentifier, SIGKILL) != 0 else { return nil }
                        let failure = errno
                        guard failure != ESRCH, let continuation = state.continuation else { return nil }
                        state.continuation = nil
                        return (continuation, TerminationFailure(process: process, executable: executable, errnoValue: failure))
                    }
                    if let (continuation, failure) = pending {
                        continuation.resume(throwing: failure)
                    }
                }
            }
        }
        try Task.checkCancellation()
        let text = try read(logURL, retainingLargeLogsIn: destination)
        try Task.checkCancellation()
        guard status == 0 else {
            let diagnostic = try read(errorURL, retainingLargeLogsIn: destination)
            throw NativeRuntimeError.invocation("\(URL(filePath: executable).lastPathComponent) exited with \(status): \(text)\(diagnostic)")
        }
        return text
    }

    private func read(_ file: URL, retainingLargeLogsIn destination: URL?) throws -> String {
        guard let destination else { return String(decoding: try Data(contentsOf: file), as: UTF8.self) }
        // MCP carries tool output twice, as text and as structured content. Keep large
        // snippet logs outside the temporary build instead of serializing both copies.
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size <= NativeMCPSession.defaultMessageBytes else {
            let saved = destination.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: saved)
            return "Full output (\(size) bytes) saved to \(saved.path)\n"
        }
        try handle.seek(toOffset: 0)
        return String(decoding: try handle.read(upToCount: Int(size)) ?? Data(), as: UTF8.self)
    }

    // Swift prints its jobs on stdout. Clang emits a quoted invocation per
    // line on stderr, alongside its target and toolchain diagnostics.
    func compilerJobs(_ command: [String], sdk: String, directory: URL?, scratch: URL) async throws -> [[String]] {
        guard let driver = command.first else { return [] }
        let syntax = NativePreviewBuildInputs.ResponseFileSyntax.driver(command)
        let swift = syntax == .swiftDriver
        var arguments = Array(command.dropFirst())
        if swift {
            // Files produced only by a dry run disappear on driver exit.
            let end = arguments.firstIndex(of: "--") ?? arguments.endIndex
            arguments.insert(contentsOf: ["-driver-filelist-threshold", String(Int.max), "-disable-batch-mode",
                                          "-disable-bridging-pch"], at: end)
        }
        let flags = scratch.appendingPathComponent("LinkSources.rsp")
        try NativePreviewBuildInputs.writeResponseArguments(arguments, to: flags, syntax: syntax)
        let diagnostics = scratch.appendingPathComponent("Driver.log")
        let executable = driver.hasPrefix("/") ? driver : "/usr/bin/xcrun"
        let prefix = driver.hasPrefix("/") ? [] : ["--sdk", sdk, driver]
        let output = try await run(executable, prefix + [swift ? "-driver-print-jobs" : "-###", "@" + flags.path],
            environment: ["TMPDIR": scratch.path], directory: directory, errorLog: diagnostics)
        let plan = swift ? output : try String(contentsOf: diagnostics, encoding: .utf8)
        return plan.split(whereSeparator: \.isNewline).map { NativePreviewBuildInputs.splitArguments(String($0), shellQuoted: swift) }
    }

    // Process limits the number of arguments even when they fit in ARG_MAX.
    // Swift must also use a response file when it starts Clang for the final link.
    func runCompiler(_ command: [String], responseFile: URL, sdk: String? = nil, directory: URL? = nil, errorLog: URL? = nil) async throws {
        // Both drivers select their frontend before expanding response files.
        let frontend = command.dropFirst().first.map { ["-frontend", "-cc1", "-cc1as"].contains($0) } == true
        let syntax = NativePreviewBuildInputs.ResponseFileSyntax.driver(command)
        try NativePreviewBuildInputs.writeResponseArguments(command.dropFirst(frontend ? 2 : 1), to: responseFile, syntax: syntax)
        var flags = frontend ? [command[1]] : []
        if syntax == .swiftDriver { flags.append("-driver-force-response-files") }
        flags.append("@" + responseFile.path)
        var overrides: [String: String] = [:]
        // A staged link can invoke Clang on source files. After filtering the
        // project's cache arguments, the driver would write to the user's cache.
        if !frontend { overrides["CLANG_MODULE_CACHE_PATH"] = responseFile.appendingPathExtension("modules").path }
        // A standalone assembler takes its log path from the environment.
        if environment["AS_SECURE_LOG_FILE"] != nil {
            overrides["AS_SECURE_LOG_FILE"] = responseFile.appendingPathExtension("as.log").path
        }
        if let sdk {
            _ = try await run("/usr/bin/xcrun", ["--sdk", sdk, command[0]] + flags, environment: overrides,
                              directory: directory, errorLog: errorLog)
        } else {
            _ = try await run(command[0], flags, environment: overrides, directory: directory, errorLog: errorLog)
        }
    }

    func xcrun(_ arguments: [String], environment: [String: String] = [:],
               retainingLargeLogsIn destination: URL? = nil) async throws -> String {
        try await run("/usr/bin/xcrun", arguments, environment: environment, retainingLargeLogsIn: destination)
    }
}
