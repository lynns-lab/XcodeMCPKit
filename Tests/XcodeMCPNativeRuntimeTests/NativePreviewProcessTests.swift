import Foundation
import Synchronization
import Testing
import XcodeMCPWire
@testable import XcodeMCPNativeRuntime

@Suite
@MainActor
struct NativePreviewProcessTests {
    @Test func rendererDirectoryEventsObserveAtomicReplacements() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("PreviewRequest.json")
        try Data("before".utf8).write(to: file, options: .atomic)

        let value = try await PreviewRendererFileEvents.withEvents(in: fixture.root) { changes, _ in
            #expect(try String(contentsOf: file, encoding: .utf8) == "before")
            var events = changes.makeAsyncIterator()
            let registered = await events.next()
            #expect(registered != nil)

            try Data("after".utf8).write(to: file, options: .atomic)
            let changed = await events.next()
            #expect(changed != nil)
            return try String(contentsOf: file, encoding: .utf8)
        }
        #expect(value == "after")
    }

    @Test func cancelledRendererDirectoryWaitFinishes() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let ready = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { ready.continuation.finish() }
            try await PreviewRendererFileEvents.withEvents(in: fixture.root) { changes, _ in
                var events = changes.makeAsyncIterator()
                _ = await events.next()
                ready.continuation.yield(())
                while await events.next() != nil { try Task.checkCancellation() }
                try Task.checkCancellation()
            }
        }
        defer { task.cancel() }
        var readiness = ready.stream.makeAsyncIterator()
        _ = await readiness.next()
        task.cancel()

        do {
            try await task.value
            Issue.record("A cancelled renderer directory wait returned success")
        } catch is CancellationError {}
    }

    @Test func localizedRendererUsesRequestedBundleResourcesAndLocale() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = fixture.root.appendingPathComponent("Localized.app")
        let executable = app.appendingPathComponent("Contents/MacOS/Localized")
        let resources = app.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        for (language, text) in [("en", "Hello"), ("ja", "こんにちは")] {
            let directory = resources.appendingPathComponent("\(language).lproj")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("\"Greeting\" = \"\(text)\";\n".utf8).write(to: directory.appendingPathComponent("Localizable.strings"))
        }
        let info = ["CFBundleExecutable": "Localized", "CFBundleIdentifier": "dev.lynnswap.LocalizationFixture",
                    "CFBundleDevelopmentRegion": "en", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let source = fixture.root.appendingPathComponent("Localized.m")
        try Data(#"""
        #import <Foundation/Foundation.h>
        int main(void) {
            @autoreleasepool {
                puts([[NSBundle mainBundle] localizedStringForKey:@"Greeting" value:@"missing" table:nil].UTF8String);
                puts([NSLocale currentLocale].localeIdentifier.UTF8String);
            }
        }
        """#.utf8).write(to: source)
        try await previewBinaryOutput("/usr/bin/xcrun",
                                      ["--sdk", "macosx", "clang", "-framework", "Foundation", source.path, "-o", executable.path])
        for (locale, greeting) in [("ja_JP", "こんにちは"), ("en_US", "Hello")] {
            let output = try await fixture.process.run(executable.path, NativePreviewTool.rendererArguments(localization: locale))
            #expect(output == "\(greeting)\n\(locale)\n")
        }
    }

    @Test func diagnosticsDoNotCorruptCommandOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let output = try await fixture.process.run("/bin/sh", ["-c", "printf 'render-output'; printf 'render-diagnostic' >&2"])
        #expect(output == "render-output")
    }

    @Test func commandFailureIncludesItsDiagnostics() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        do {
            _ = try await fixture.process.run("/bin/sh", ["-c", "printf 'render-failed' >&2; exit 7"])
            Issue.record("A failed preview command returned success")
        } catch let error as NativeRuntimeError {
            #expect(error.description.contains("exited with 7"))
            #expect(error.description.contains("render-failed"))
        }
    }

    @Test func oversizedSnippetOutputSurvivesBuildCleanup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let limit = NativeMCPSession.defaultMessageBytes
        let result = try await NativePreviewTool.withStagedDirectory(in: fixture.root) { directory in
            try await fixture.process.run("/bin/dd", ["if=/dev/zero", "bs=1", "count=1", "seek=\(limit)"],
                outputLog: directory.appendingPathComponent("out.log"), retainingLargeLogsIn: fixture.root)
        }
        let saved = fixture.root.appendingPathComponent("out.log")
        #expect(result.contains(saved.path))
        #expect(result.contains("\(limit + 1) bytes"))
        #expect(try saved.resourceValues(forKeys: [.fileSizeKey]).fileSize == limit + 1)
    }

    @Test func cancelledCommandFinishesAfterItsChildExits() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let log = fixture.root.appendingPathComponent("out.log")
        let (task, pid) = try await fixture.startChild(ignoringTermination: false, outputLog: log)
        defer { task.cancel() }
        // Cancelling must not try to read the output, even if the log has disappeared.
        try FileManager.default.removeItem(at: log)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("A cancelled preview command returned success")
        } catch is CancellationError {}
        #expect(kill(pid, 0) == -1)
    }

    @Test(arguments: [false, true])
    func cancellationWaitsForDescendantsInAnotherProcessGroup(denyKill: Bool) async throws {
        let fixture = try Fixture { pid, signal in
            if denyKill && signal == SIGKILL {
                errno = EPERM
                return -1
            }
            return kill(pid, signal)
        }
        defer { fixture.remove() }
        let (task, pid) = try await fixture.startChild("""
            set -m
            /bin/sh -c 'trap "" TERM; echo $$ > "$1"; exec /bin/sleep 15' child "$1" &
            wait
            """)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("A cancelled preview command returned success")
        } catch is CancellationError {
            #expect(!denyKill)
            #expect(kill(pid, 0) == -1)
        } catch {
            #expect(denyKill)
            #expect(String(describing: error).contains("PID \(pid)"))
            if denyKill { #expect(kill(pid, SIGKILL) == 0) }
        }
    }

    @Test func cancelledCommandThatIgnoresTerminationIsReaped() async throws {
        let forced = Mutex<ContinuousClock.Instant?>(nil)
        let fixture = try Fixture { pid, signal in
            if signal == SIGKILL { forced.withLock { $0 = .now } }
            return kill(pid, signal)
        }
        defer { fixture.remove() }
        let (task, pid) = try await fixture.startChild(ignoringTermination: true)
        let cancelledAt = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("A cancelled preview command returned success")
        } catch is CancellationError {}
        let forcedAt = try #require(forced.withLock { $0 })
        #expect(cancelledAt.duration(to: forcedAt) < .seconds(5))
        #expect(kill(pid, 0) == -1)
    }

    @Test func failedCancellationReportsItsLiveChildAndObservesItsEventualExit() async throws {
        let forced = Mutex<ContinuousClock.Instant?>(nil)
        let fixture = try Fixture(sendSignal: { identifier, signal in
            if signal == SIGKILL {
                forced.withLock { $0 = .now }
                errno = EPERM
                return -1
            }
            return kill(identifier, signal)
        })
        defer { fixture.remove() }
        let (task, pid) = try await fixture.startChild(ignoringTermination: true)
        let cancelledAt = ContinuousClock.now
        task.cancel()
        var terminationFailure: NativePreviewProcess.TerminationFailure?
        do {
            _ = try await task.value
            Issue.record("A failed cancellation returned success")
        } catch let error as NativePreviewProcess.TerminationFailure {
            terminationFailure = error
        }
        let failure = try #require(terminationFailure)
        defer { if failure.process.isRunning { _ = kill(pid, SIGKILL) } }
        let forcedAt = try #require(forced.withLock { $0 })
        #expect(cancelledAt.duration(to: forcedAt) < .seconds(5))
        #expect(failure.errnoValue == EPERM)
        #expect(failure.executable == "/bin/sh")
        #expect(failure.processIdentifier == pid)
        #expect(failure.description.contains("may still be running"))
        #expect(failure.process.isRunning)
        #expect(kill(pid, 0) == 0)

        #expect(kill(pid, SIGKILL) == 0)
        let exitDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while failure.process.terminationHandler != nil, ContinuousClock.now < exitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!failure.process.isRunning)
        #expect(failure.process.terminationHandler == nil)
        let alive = kill(pid, 0)
        let exitErrno = errno
        #expect(alive == -1)
        #expect(exitErrno == ESRCH)
    }

    @MainActor
    private struct Fixture {
        let root: URL
        let process: NativePreviewProcess

        init(sendSignal: @escaping @Sendable (Int32, Int32) -> Int32 = { kill($0, $1) }) throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
            let app = root.appendingPathComponent("Xcode.app")
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Frameworks/IDEFoundation.framework"), withIntermediateDirectories: true)
            process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: app), artifacts: root,
                                           sendSignal: sendSignal)
        }

        func startChild(ignoringTermination: Bool, outputLog: URL? = nil) async throws -> (Task<String, any Error>, Int32) {
            let trap = ignoringTermination ? "trap '' TERM; " : ""
            return try await startChild(trap + #"echo $$ > "$1" && exec /bin/sleep 60"#, outputLog: outputLog)
        }

        func startChild(_ command: String, outputLog: URL? = nil) async throws -> (Task<String, any Error>, Int32) {
            let marker = root.appendingPathComponent("pid")
            let task = Task { try await process.run("/bin/sh", ["-c", command, "sh", marker.path], outputLog: outputLog) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            do {
                // The main actor can resume after the deadline with a ready child.
                while true {
                    if let value = try? String(contentsOf: marker, encoding: .utf8),
                       value.hasSuffix("\n"), let pid = Int32(value.dropLast()) {
                        return (task, pid)
                    }
                    try #require(ContinuousClock.now < deadline, "The child did not publish its PID")
                    try await Task.sleep(for: .milliseconds(10))
                }
            } catch {
                task.cancel()
                // The failed-termination fixture deliberately denies SIGKILL.
                if case .failure(let failure as NativePreviewProcess.TerminationFailure) = await task.result,
                   failure.process.isRunning {
                    #expect(kill(failure.processIdentifier, SIGKILL) == 0)
                }
                throw error
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
