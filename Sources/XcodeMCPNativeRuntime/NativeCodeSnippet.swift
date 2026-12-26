import Foundation
import XcodeMCPWire

/// Compiles a snippet in the selected source file with Xcode's preview compilation command.
/// Only the snippet executable links the replacement object. The project's sources and build products stay intact.
struct NativeCodeSnippet: Decodable {
    let workspaceIdentifier: String
    let sourceFilePath: String
    let codeSnippet: String
    let purpose: String
    let timeout: Int?

    func failure(_ cause: any Error, in directory: URL) -> JSONValue {
        let details = String(describing: cause)
        var fields: [String: JSONValue] = [
            "message": .string("Could not run the snippet in \(sourceFilePath)"),
            "summary": .string(details),
        ]
        // Module-map warnings can precede the first source diagnostic by many lines.
        if let diagnostic = details.split(whereSeparator: \.isNewline).first(where: { $0.contains(": error: ") }) {
            let file = directory.appendingPathComponent("RunCodeSnippet-ErrorDetails.txt")
            do {
                try details.write(to: file, atomically: true, encoding: .utf8)
                fields["detailsPath"] = .string(file.path)
                fields["summary"] = .string(String(diagnostic))
            } catch {
                fields["summary"] = .string("\(details)\nCould not save the diagnostic details: \(error)")
            }
        }
        return .object(["error": .object(fields)])
    }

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
              let overlay = command.lastIndex(of: "-vfsoverlay"), command.indices.contains(overlay + 1) else {
            throw NativePipelineRequired(reason: "Xcode did not provide a per-file Swift compilation command for \(source.lastPathComponent).")
        }

        let replacement = directory.appendingPathComponent("Snippet.swift")
        let mapping = directory.appendingPathComponent("Snippet.json")
        let original = try String(contentsOf: source, encoding: .utf8)
        try sourceText(original: original, entry: entry).write(to: replacement, atomically: true, encoding: .utf8)
        let root = ["type": "file", "name": command[primary + 1], "external-contents": replacement.path]
        try JSONSerialization.data(withJSONObject: ["version": 0, "use-external-names": false, "roots": [root]]).write(to: mapping)
        command[overlay + 1] = mapping.path
        // Script globals use a different access convention when compiled as a library.
        // Every Swift caller must see it, including indirect callers in other source files.
        let swiftFiles = target.sourceFiles.filter { $0.pathExtension == "swift" }
        let script = !command.contains("-parse-as-library") && swiftFiles.contains { $0.lastPathComponent == "main.swift" }
        let inputs = script ? Array(swiftFiles) : [source]
        let names = Set(inputs.map { $0.deletingPathExtension().appendingPathExtension("o").lastPathComponent })
        let retained = target.objectFiles.filter { !names.contains($0.lastPathComponent) }
        guard target.objectFiles.count - retained.count == inputs.count else {
            throw NativePipelineRequired(reason: "Xcode did not identify the compiled objects for \(source.lastPathComponent).")
        }
        let object = directory.appendingPathComponent("Snippet.o")
        command[output + 1] = object.path
        if let index = command.lastIndex(of: "-serialize-diagnostics-path"), command.indices.contains(index + 1) {
            command[index + 1] = directory.appendingPathComponent("Snippet.dia").path
        }
        if script { command.remove(at: primary) }
        if !command.contains("-parse-as-library") { command.append("-parse-as-library") }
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
        return (command, retained + [object])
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
            throw NativePipelineRequired(reason: "The Swift compilation command did not specify a target and SDK for the snippet.")
        }
        var arguments = ["--sdk", platform.sdk, "swiftc", "-target", compiler[index + 1], "-sdk", paths.physical(compiler[sdk + 1]), "-lc++"]
        arguments += NativePreviewStaging.sanitizerArguments(for: [target] + target.dependencies)
        if compiler.contains("-profile-generate") { arguments.append("-profile-generate") }
        arguments += objects.map(\.path)
        let inputs = try target.linkedInputs()
        var linked = try NativePreviewStaging.linkInputs(for: target.dependencies).merged
        linked.formUnion(target.objectFiles.map { $0.resolvingSymlinksInPath() })
        if let product = target.outputURL { linked.insert(product.resolvingSymlinksInPath()) }
        var runPaths: Set<String> = ["/usr/lib/swift"]
        func addRunPath(_ path: String) {
            if runPaths.insert(path).inserted { arguments += ["-Xlinker", "-rpath", "-Xlinker", path] }
        }
        let flags = target.linkArguments(in: target.linkCommandLine).map(\.value)
        for (index, flag) in flags.enumerated() {
            if ["-ObjC", "-all_load", "-noall_load"].contains(flag) {
                arguments += ["-Xlinker", flag]
            } else if flag == "-rpath", flags.indices.contains(index + 1) {
                let path = paths.physical(flags[index + 1])
                addRunPath(path)
                if let output = target.outputURL, path.hasPrefix("@loader_path/") || path.hasPrefix("@executable_path/") {
                    let relative = path.drop(while: { $0 != "/" }).dropFirst()
                    addRunPath(output.deletingLastPathComponent().appendingPathComponent(String(relative)).standardizedFileURL.path)
                }
            } else if ["-force_load", "-weak_library"].contains(flag), flags.indices.contains(index + 1),
                      let file = target.url(for: flags[index + 1]), linked.insert(file.resolvingSymlinksInPath()).inserted {
                arguments += ["-Xlinker", flag, "-Xlinker", file.path]
            }
        }
        for path in target.searchPaths(in: compiler) + target.searchPaths(in: flags) {
            let physical = paths.physical(path.url.path)
            arguments += [path.argument, physical]
            addRunPath(physical)
        }
        for library in inputs.libraries {
            if let file = library.file, !linked.insert(file.resolvingSymlinksInPath()).inserted { continue }
            arguments += library.framework ? ["-framework", library.name] : ["-l" + library.name]
        }
        for dependency in target.dependencies {
            guard let file = dependency.outputURL, linked.insert(file.resolvingSymlinksInPath()).inserted else { continue }
            arguments += ["-Xlinker", file.path]
        }
        for file in inputs.files {
            guard ["o", "a", "dylib", "tbd"].contains(file.pathExtension)
                || NativePreviewStaging.frameworkBundle(containing: file)?.deletingPathExtension().lastPathComponent == file.lastPathComponent,
                FileManager.default.fileExists(atPath: file.path), linked.insert(file.resolvingSymlinksInPath()).inserted else { continue }
            arguments += ["-Xlinker", file.path]
        }
        // Keep the target's @main available to the snippet, but start execution at the snippet itself.
        arguments += ["-Xlinker", "-e", "-Xlinker", "_" + entry, "-o", executable.path]
        return arguments
    }
}
