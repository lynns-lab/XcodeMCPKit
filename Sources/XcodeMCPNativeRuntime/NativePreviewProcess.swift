import Foundation
import Darwin
import Synchronization

@MainActor
final class NativePreviewProcess {
    nonisolated struct TerminationFailure: Error, CustomStringConvertible {
        let process: Process
        let executable: String
        let errnoValue: Int32
        var cleanupFailure: String?

        var processIdentifier: Int32 { process.processIdentifier }

        var description: String {
            let failure = NSError(domain: NSPOSIXErrorDomain, code: Int(errnoValue))
            let message = "Could not send SIGKILL to \(executable) (PID \(processIdentifier)): \(failure); the process may still be running"
            return [message, cleanupFailure].compactMap { $0 }.joined(separator: "\n")
        }
    }

    // Foundation's Process can give each child a separate process group. Read
    // the tree before terminating the launcher, while the parent IDs still match.
    private nonisolated struct Descendant: Equatable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64

        init?(_ pid: pid_t, parent: pid_t? = nil) throws {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            guard unsafe proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
                if errno == ESRCH || errno == ENOENT { return nil }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if let parent, info.pbi_ppid != parent { return nil }
            self.pid = pid
            seconds = info.pbi_start_tvsec
            microseconds = info.pbi_start_tvusec
        }

        private func childPIDs() throws -> ArraySlice<pid_t> {
            let capacity = proc_listchildpids(pid, nil, 0)
            guard capacity >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            if capacity == 0 { return [] }
            var pids = [pid_t](repeating: 0, count: Int(capacity))
            let count = pids.withUnsafeMutableBytes { buffer in
                unsafe proc_listchildpids(pid, buffer.baseAddress, Int32(buffer.count))
            }
            guard count >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            guard count > 0, try Self(pid) == self else { return [] }
            return pids.prefix(Int(count))
        }

        static func terminateAll(of launcher: pid_t, using sendSignal: @escaping @Sendable (Int32, Int32) -> Int32) -> Task<Void, any Error>? {
            var pending: [Self] = []
            var descendants: [Self] = []
            var failures: [String] = []
            do {
                guard let root = try Self(launcher, parent: getpid()) else { return nil }
                pending.append(root)
            } catch { failures.append("Could not identify process \(launcher): \(error)") }
            while let parent = pending.popLast() {
                let children: ArraySlice<pid_t>
                do { children = try parent.childPIDs() }
                catch {
                    failures.append("Could not list children of PID \(parent.pid): \(error)")
                    continue
                }
                for pid in children where pid > 0 {
                    do {
                        guard let child = try Self(pid, parent: parent.pid) else { continue }
                        descendants.append(child)
                        pending.append(child)
                    } catch { failures.append("Could not identify child PID \(pid): \(error)") }
                }
            }
            guard !descendants.isEmpty || !failures.isEmpty else { return nil }
            // Cleanup must outlive task cancellation, even if the launcher exits first.
            return Task {
                for signal in [SIGTERM, SIGKILL] where !descendants.isEmpty {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                    var first = true
                    repeat {
                        descendants.removeAll { child in
                            do {
                                // A PID can be reused between the two signals.
                                guard try Self(child.pid) == child else { return true }
                                if first, sendSignal(child.pid, signal) != 0 {
                                    if errno == ESRCH { return true }
                                    if signal == SIGKILL { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                                }
                                return false
                            } catch {
                                failures.append("Could not stop child PID \(child.pid): \(error)")
                                return true
                            }
                        }
                        if descendants.isEmpty { break }
                        first = false
                        try await Task.sleep(for: .milliseconds(25))
                    } while ContinuousClock.now < deadline
                }
                failures += descendants.map { "Child PID \($0.pid) may still be running" }
                if !failures.isEmpty { throw NativeRuntimeError.invocation(failures.joined(separator: "\n")) }
            }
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
        typealias Completion = CheckedContinuation<Result<Int32, any Error>, Never>
        let cancellation = Mutex((cancelled: false, continuation: Completion?.none, cleanup: Task<Void, any Error>?.none))
        let result: Result<Int32, any Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                process.terminationHandler = { [process] completed in
                    defer { process.terminationHandler = nil }
                    let pending = cancellation.withLock { state in
                        let pending = state.continuation
                        state.continuation = nil
                        return pending
                    }
                    pending?.resume(returning: .success(completed.terminationStatus))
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
                    pending?.resume(returning: .failure(error))
                }
            }
        } onCancel: {
            let running = cancellation.withLock { state in
                state.cancelled = true
                guard process.isRunning else { return false }
                state.cleanup = Descendant.terminateAll(of: process.processIdentifier, using: sendSignal)
                return true
            }
            if running {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    let pending = cancellation.withLock { state -> (Completion, TerminationFailure)? in
                        guard process.isRunning, sendSignal(process.processIdentifier, SIGKILL) != 0 else { return nil }
                        let failure = errno
                        guard failure != ESRCH, let continuation = state.continuation else { return nil }
                        state.continuation = nil
                        return (continuation, TerminationFailure(process: process, executable: executable, errnoValue: failure))
                    }
                    if let (continuation, failure) = pending {
                        continuation.resume(returning: .failure(failure))
                    }
                }
            }
        }
        if let cleanup = cancellation.withLock({ $0.cleanup }) {
            do { try await cleanup.value }
            catch {
                if case .failure(var failure as TerminationFailure) = result {
                    failure.cleanupFailure = String(describing: error)
                    throw failure
                }
                throw error
            }
        }
        let status = try result.get()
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
