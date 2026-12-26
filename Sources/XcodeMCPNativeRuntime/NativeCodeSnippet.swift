import Foundation

/// Compiles a snippet in the selected source file with Xcode's preview compilation command.
/// Only the snippet executable links the replacement object. The project's sources and build products stay intact.
struct NativeCodeSnippet: Decodable {
    let workspaceIdentifier: String
    let sourceFilePath: String
    let codeSnippet: String
    let purpose: String
    let timeout: Int?

    struct Program {
        let executable: URL
        let environment: [String: String]
    }

    @MainActor
    func build(source: URL, target: NativePreviewBuild.Target, platform: NativePreviewPlatform,
               directory: URL, process: NativePreviewProcess) async throws -> Program {
        let entry = "XcodeMCPSnippet_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let paths = CompilerPaths(target.compileCommandLine)
        let (compiler, objects) = try compileCommand(source: source, target: target, entry: entry, directory: directory, paths: paths)
        let executable = try stageResources(target: target, platform: platform, directory: directory)
        let linker = try linkCommand(target: target, platform: platform, entry: entry, objects: objects, executable: executable, paths: paths)
        let workingDirectory = target.linkerWorkingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
        _ = try await process.run(compiler[0], Array(compiler.dropFirst()), directory: workingDirectory)
        _ = try await process.xcrun(linker)
        try Task.checkCancellation()

        var environment = ["LLVM_PROFILE_FILE": "/dev/null", "XCODE_RUNNING_FOR_PREVIEWS": "1"]
        if !target.resourceURLs.isEmpty { environment["PACKAGE_RESOURCE_BUNDLE_PATH"] = directory.path }
        return Program(executable: executable, environment: environment)
    }

    private func sourceText(original: String, entry: String) -> String {
        """
        \(original)

        import func Darwin.exit
        import func CoreFoundation.CFRunLoopRun

        @_Concurrency.MainActor private func \(entry)_body() async throws {
        \(codeSnippet)
        }

        @c(\(entry))
        public func \(entry)_main() {
            _Concurrency.Task { @_Concurrency.MainActor in
                do { try await \(entry)_body() }
                catch {
                    Swift.print(error)
                    Darwin.exit(1)
                }
                Darwin.exit(0)
            }
            CoreFoundation.CFRunLoopRun()
        }

        """
    }

    // The overlay must name the compiler's virtual input. File reads and the separate
    // linker invocation need the physical paths supplied for diagnostic replay.
    private struct CompilerPaths {
        let prefixes: [(virtual: String, physical: String)]

        init(_ command: [String]) {
            prefixes = command.indices.compactMap { index -> (String, String)? in
                guard command[index] == "-cache-replay-prefix-map", command.indices.contains(index + 2) else { return nil }
                return (command[index + 1], command[index + 2])
            }.sorted { $0.0.count > $1.0.count }
        }

        func physical(_ path: String) -> String {
            for (virtual, physical) in prefixes where path == virtual || path.hasPrefix(virtual + "/") {
                return physical + path.dropFirst(virtual.count)
            }
            return path
        }
    }

    @MainActor
    private func compileCommand(source: URL, target: NativePreviewBuild.Target, entry: String,
                                directory: URL, paths: CompilerPaths) throws -> (command: [String], objects: [URL]) {
        var command = target.compileCommandLine
        guard let primary = command.lastIndex(of: "-primary-file"), command.indices.contains(primary + 1),
              let file = target.url(for: paths.physical(command[primary + 1])),
              file.resolvingSymlinksInPath() == source.resolvingSymlinksInPath(),
              let output = command.lastIndex(of: "-o"), command.indices.contains(output + 1),
              let overlay = command.lastIndex(of: "-vfsoverlay"), command.indices.contains(overlay + 1)
        else { throw NativePipelineRequired() }

        let replacement = directory.appendingPathComponent("Snippet.swift")
        let mapping = directory.appendingPathComponent("Snippet.json")
        let original = try String(contentsOf: source, encoding: .utf8)
        try sourceText(original: original, entry: entry).write(to: replacement, atomically: true, encoding: .utf8)
        let root = ["type": "file", "name": command[primary + 1], "external-contents": replacement.path]
        try JSONSerialization.data(withJSONObject: ["version": 0, "use-external-names": false, "roots": [root]]).write(to: mapping)
        command[overlay + 1] = mapping.path
        var objects = target.objectFiles
        func stagedObject(for input: URL) throws -> URL {
            let name = input.deletingPathExtension().appendingPathExtension("o").lastPathComponent
            let matches = objects.indices.filter { objects[$0].lastPathComponent == name }
            guard matches.count == 1, let index = matches.first else { throw NativePipelineRequired() }
            objects[index] = directory.appendingPathComponent(name)
            return objects[index]
        }
        let object = try stagedObject(for: source)
        command[output + 1] = object.path
        let diagnostics = command.lastIndex(of: "-serialize-diagnostics-path")
        if let diagnostics, command.indices.contains(diagnostics + 1) {
            command[diagnostics + 1] = object.deletingPathExtension().appendingPathExtension("dia").path
        }
        // Xcode computes the explicit module graph before the snippet is added. Keep its
        // resolved modules, but allow the entry point to import Darwin and CoreFoundation.
        for index in command.indices.reversed() {
            if command[index] == "-disable-implicit-swift-modules" {
                command.remove(at: index)
            } else if command[index] == "-Xcc", command.indices.contains(index + 1),
                      ["-fno-implicit-modules", "-fno-implicit-module-maps"].contains(command[index + 1]) {
                command.removeSubrange(index...index + 1)
            }
        }
        // A script initializes its globals in main, which the snippet must not run. Compile
        // main.swift with library semantics even when the selected file only references it.
        if !command.contains("-parse-as-library") {
            command.append("-parse-as-library")
            if source.lastPathComponent != "main.swift",
               let main = target.sourceFiles.first(where: { $0.lastPathComponent == "main.swift" }) {
                guard let index = command.firstIndex(where: { paths.physical($0) == main.path }) else { throw NativePipelineRequired() }
                let other = try stagedObject(for: main)
                let path = command.remove(at: index)
                command += ["-primary-file", path, "-o", other.path]
                if diagnostics != nil {
                    command += ["-serialize-diagnostics-path", other.deletingPathExtension().appendingPathExtension("dia").path]
                }
            }
        }
        return (command, objects)
    }

    @MainActor
    private func stageResources(target: NativePreviewBuild.Target, platform: NativePreviewPlatform, directory: URL) throws -> URL {
        let files = FileManager.default
        for bundle in target.resourceURLs {
            try files.copyItem(at: bundle, to: directory.appendingPathComponent(bundle.lastPathComponent))
        }
        guard let output = target.outputURL,
              let product = NativePreviewStaging.productBundle(containing: output) ?? NativePreviewStaging.frameworkBundle(containing: output),
              let bundle = Bundle(url: product), let resources = bundle.resourceURL?.resolvingSymlinksInPath() else {
            return directory.appendingPathComponent("Snippet")
        }
        let name = product.deletingPathExtension().lastPathComponent
        let staged = directory.appendingPathComponent(name + ".app", isDirectory: true)
        let stagedResources = platform.resourcesDirectory(in: staged)
        try files.createDirectory(at: platform.executableDirectory(in: staged), withIntermediateDirectories: true)
        try files.createDirectory(at: stagedResources, withIntermediateDirectories: true)
        if files.fileExists(atPath: resources.path) {
            for item in try files.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil) {
                if item.lastPathComponent == "_CodeSignature" || item.lastPathComponent == name
                    || item.lastPathComponent == "Info.plist" || item.pathExtension == "dylib" { continue }
                try files.copyItem(at: item, to: stagedResources.appendingPathComponent(item.lastPathComponent))
            }
        }
        let info = product.pathExtension == "framework" ? resources.appendingPathComponent("Info.plist") : platform.infoURL(in: product)
        try files.copyItem(at: info, to: platform.infoURL(in: staged))
        return platform.executableDirectory(in: staged).appendingPathComponent(name)
    }

    @MainActor
    private func linkCommand(target: NativePreviewBuild.Target, platform: NativePreviewPlatform,
                             entry: String, objects: [URL], executable: URL, paths: CompilerPaths) throws -> [String] {
        let compiler = target.compileCommandLine
        guard let index = compiler.firstIndex(of: "-target"), compiler.indices.contains(index + 1),
              let sdk = compiler.firstIndex(of: "-sdk"), compiler.indices.contains(sdk + 1) else {
            throw NativePipelineRequired()
        }
        var arguments = ["--sdk", platform.sdk, "swiftc", "-target", compiler[index + 1], "-sdk", paths.physical(compiler[sdk + 1])]
        if compiler.contains("-profile-generate") { arguments.append("-profile-generate") }
        arguments += objects.map(\.path)
        let inputs = try target.linkedInputs()
        var runPaths: Set<String> = ["/usr/lib/swift"]
        for path in target.searchPaths(in: compiler) + target.searchPaths(in: target.linkCommandLine) {
            let physical = paths.physical(path.url.path)
            arguments += [path.argument, physical]
            if runPaths.insert(physical).inserted {
                arguments += ["-Xlinker", "-rpath", "-Xlinker", physical]
            }
        }
        for library in inputs.libraries {
            arguments += library.framework ? ["-framework", library.name] : ["-l" + library.name]
        }
        var linked = Set(target.objectFiles + inputs.libraries.compactMap(\.file))
        for dependency in target.dependencies {
            guard let file = dependency.outputURL, linked.insert(file).inserted else { continue }
            arguments += ["-Xlinker", file.path]
        }
        for file in inputs.files where file != target.outputURL && ["o", "a", "dylib"].contains(file.pathExtension)
            && FileManager.default.fileExists(atPath: file.path) && linked.insert(file).inserted {
            arguments.append(file.path)
        }
        // Keep the target's @main available to the snippet, but start execution at the snippet itself.
        arguments += ["-Xlinker", "-e", "-Xlinker", "_" + entry, "-o", executable.path]
        return arguments
    }
}
