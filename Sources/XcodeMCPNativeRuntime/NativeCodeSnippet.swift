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
        let objects = try await compile(source: source, target: target, entry: entry, directory: directory, paths: paths, process: process)
        let executable = try stageResources(target: target, platform: platform, directory: directory)
        let driver = directory.appendingPathComponent("Driver.swift")
        try driverSource(entry: entry).write(to: driver, atomically: true, encoding: .utf8)
        let linker = try linkCommand(target: target, platform: platform, entry: entry, driver: driver,
            objects: objects, executable: executable, paths: paths)
        _ = try await process.xcrun(linker)
        try Task.checkCancellation()

        var environment = ["LLVM_PROFILE_FILE": "/dev/null", "XCODE_RUNNING_FOR_PREVIEWS": "1"]
        if !target.resourceURLs.isEmpty { environment["PACKAGE_RESOURCE_BUNDLE_PATH"] = directory.path }
        return Program(executable: executable, environment: environment)
    }

    private struct SourceItem: Decodable {
        let kind: String
        let start: Int
        let end: Int
    }

    // Use the selected toolchain's parser. Only file-scope items and #if branches
    // participate, so text inside strings, comments and function bodies stays intact.
    @MainActor
    private func sourceItems(_ bytes: Data, compiler: String, directory: URL, process: NativePreviewProcess) async throws -> [SourceItem] {
        let parser = """
        import Foundation
        import SwiftParser
        import SwiftSyntax

        let syntax = Parser.parse(source: try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8))
        var spans = [[String: Any]]()
        func classify(_ items: CodeBlockItemListSyntax) {
            for item in items {
                if let config = item.item.as(IfConfigDeclSyntax.self) {
                    for clause in config.clauses {
                        if case .statements(let items) = clause.elements { classify(items) }
                    }
                } else {
                    spans.append(["kind": item.item.is(ImportDeclSyntax.self) ? "import" : item.item.is(VariableDeclSyntax.self) ? "binding" : "body",
                                  "start": item.positionAfterSkippingLeadingTrivia.utf8Offset, "end": item.endPositionBeforeTrailingTrivia.utf8Offset])
                }
            }
        }
        classify(syntax.statements)
        print(String(decoding: try JSONSerialization.data(withJSONObject: spans), as: UTF8.self))
        """
        let input = directory.appendingPathComponent("SyntaxInput.swift")
        try bytes.write(to: input)
        let host = URL(filePath: compiler).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib/swift/host")
        let json = try await process.xcrun(["--sdk", "macosx", "swift", "-I", host.path, "-L", host.path, "-e", parser, input.path])
        let items = try JSONDecoder().decode([SourceItem].self, from: Data(json.utf8))
        guard items.allSatisfy({ 0 <= $0.start && $0.start <= $0.end && $0.end <= bytes.count }) else {
            throw NativePipelineRequired(reason: "The Swift parser returned an invalid source range.")
        }
        return items
    }

    @MainActor
    private func sourceText(original: String, entry: String, compiler: String, directory: URL, process: NativePreviewProcess) async throws -> String {
        var imports = ""
        var body = codeSnippet
        if codeSnippet.contains("import") {
            var statements = Data(codeSnippet.utf8)
            let items = try await sourceItems(statements, compiler: compiler, directory: directory, process: process)
            if items.contains(where: { $0.kind == "import" }) {
                // Keep directives and newlines in both copies, including a conditional
                // compilation block that mixes imports and executable statements.
                var declarations = statements
                for item in items {
                    for index in item.start..<item.end where statements[index] != 10 && statements[index] != 13 {
                        if item.kind == "import" { statements[index] = 32 }
                        else { declarations[index] = 32 }
                    }
                }
                imports = String(decoding: declarations, as: UTF8.self)
                body = String(decoding: statements, as: UTF8.self)
            }
        }
        return """
        \(original)

        \(imports)
        @_silgen_name("\(entry)_body")
        @_Concurrency.MainActor public func \(entry)_body() async throws {
        \(body)
        }

        """
    }

    // Compile the launcher in its own module so the selected file can declare names
    // like Task, Swift or Darwin. Both sides of the async call use the same Swift ABI.
    private func driverSource(entry: String) -> String {
        """
        import CoreFoundation
        import Darwin

        @_silgen_name("\(entry)_body") @MainActor func snippet() async throws

        @c(\(entry))
        public func run() {
            Task { @MainActor in
                do { try await snippet() }
                catch {
                    print(error)
                    exit(1)
                }
                exit(0)
            }
            CFRunLoopRun()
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
    private func compile(source: URL, target: NativePreviewBuild.Target, entry: String, directory: URL,
                         paths: CompilerPaths, process: NativePreviewProcess) async throws -> [URL] {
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
        let text = try await sourceText(original: original, entry: entry, compiler: command[0], directory: directory, process: process)
        try text.write(to: replacement, atomically: true, encoding: .utf8)
        let primaryPath = command[primary + 1]
        var roots = [["type": "file", "name": primaryPath, "external-contents": replacement.path]]
        command[overlay + 1] = mapping.path
        // Script globals use a different access convention when compiled as a library.
        // Every Swift caller must see it, including indirect callers in other source files.
        let swiftFiles = target.sourceFiles.filter { $0.pathExtension == "swift" }
        let script = command.contains("-parse-as-library") ? nil : swiftFiles.first { $0.lastPathComponent == "main.swift" }
        let inputs = script == nil ? [source] : Array(swiftFiles)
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
        if script != nil { command.remove(at: primary) }
        if !command.contains("-parse-as-library") { command.append("-parse-as-library") }
        // Xcode resolves explicit imports before the snippet can introduce additional ones.
        for index in command.indices.reversed() {
            if command[index] == "-disable-implicit-swift-modules" {
                command.remove(at: index)
            } else if command[index] == "-Xcc", command.indices.contains(index + 1),
                      ["-fno-implicit-modules", "-fno-implicit-module-maps"].contains(command[index + 1]) {
                command.removeSubrange(index...index + 1)
            }
        }
        let workingDirectory = target.linkerWorkingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
        func compileFiles() async throws {
            try JSONSerialization.data(withJSONObject: ["version": 0, "use-external-names": false, "roots": roots]).write(to: mapping)
            _ = try await process.run(command[0], Array(command.dropFirst()), directory: workingDirectory)
        }
        do {
            try await compileFiles()
        } catch NativeRuntimeError.invocation(let diagnostic) where script != nil {
            guard let script,
                  let index = command.firstIndex(where: { $0.hasSuffix("/main.swift") || $0 == "main.swift" }) else {
                throw NativeRuntimeError.invocation(diagnostic)
            }
            let copy = try await isolatedScript(diagnostic, compiler: command[0],
                input: command[index] == primaryPath ? replacement : script, directory: directory, process: process)
            roots.removeAll { $0["name"] == command[index] }
            roots.append(["type": "file", "name": command[index], "external-contents": copy.path])
            try await compileFiles()
        }
        return retained + [object]
    }

    // Only script globals have implicit main-actor isolation. Applying -default-isolation
    // to the entire module would also change unrelated, nonisolated helper functions.
    @MainActor
    private func isolatedScript(_ diagnostic: String, compiler: String, input: URL,
                                directory: URL, process: NativePreviewProcess) async throws -> URL {
        var bytes = try Data(contentsOf: input)
        let lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
        let locations = diagnostic.matches(of: /(?:^|\/)main\.swift:(\d+):(\d+): error:/).compactMap { match -> Int? in
            guard let line = Int(match.1), let column = Int(match.2), lines.indices.contains(line - 1),
                  column > 0, column <= lines[line - 1].count else { return nil }
            return lines[line - 1].startIndex + column - 1
        }
        guard !locations.isEmpty else { throw NativeRuntimeError.invocation(diagnostic) }
        let items = try await sourceItems(bytes, compiler: compiler, directory: directory, process: process)
        let globals = items.filter { item in
            item.kind == "binding" && locations.contains(where: { item.start <= $0 && $0 < item.end })
        }
        guard !globals.isEmpty else { throw NativeRuntimeError.invocation(diagnostic) }
        for item in globals.reversed() { bytes.insert(contentsOf: "@_Concurrency.MainActor ".utf8, at: item.start) }
        let copy = directory.appendingPathComponent("Script.swift")
        try bytes.write(to: copy)
        return copy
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
                             entry: String, driver: URL, objects: [URL], executable: URL, paths: CompilerPaths) throws -> [String] {
        let compiler = target.compileCommandLine
        guard let index = compiler.firstIndex(of: "-target"), compiler.indices.contains(index + 1),
              let sdk = compiler.firstIndex(of: "-sdk"), compiler.indices.contains(sdk + 1) else {
            throw NativePipelineRequired(reason: "The Swift compilation command did not specify a target and SDK for the snippet.")
        }
        var arguments = ["--sdk", platform.sdk, "swiftc", "-target", compiler[index + 1], "-sdk", paths.physical(compiler[sdk + 1]),
            "-parse-as-library", "-module-name", entry, driver.path, "-lc++"]
        arguments += NativePreviewStaging.sanitizerArguments(for: [target] + target.dependencies)
        if compiler.contains("-profile-generate") { arguments.append("-profile-generate") }
        arguments += objects.map(\.path)
        let inputs = try target.linkedInputs()
        let dependencies = try NativePreviewStaging.staticLinkInputs(for: target.dependencies)
        var linked = dependencies.merged.union(target.objectFiles.map { $0.resolvingSymlinksInPath() })
        if let product = target.outputURL { linked.insert(product.resolvingSymlinksInPath()) }
        var runPaths: Set<String> = ["/usr/lib/swift"]
        func addRunPath(_ path: String) {
            if runPaths.insert(path).inserted { arguments += ["-Xlinker", "-rpath", "-Xlinker", path] }
        }
        let flags = target.linkArguments(in: target.linkCommandLine).map(\.value)
        for (index, flag) in flags.enumerated() {
            if ["-ObjC", "-all_load", "-noall_load"].contains(flag) {
                arguments += ["-Xlinker", flag]
            } else if flag == "-weak_framework", flags.indices.contains(index + 1) {
                arguments += ["-Xlinker", flag, "-Xlinker", flags[index + 1]]
            } else if flag.hasPrefix("-weak-l") {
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
        for path in target.searchPaths(in: compiler) + target.searchPaths(in: flags) + dependencies.searchPaths {
            let physical = paths.physical(path.url.path)
            arguments += [path.argument, physical]
            addRunPath(physical)
        }
        for library in inputs.libraries {
            if let file = library.file, !linked.insert(file.resolvingSymlinksInPath()).inserted { continue }
            arguments += library.framework ? ["-framework", library.name] : ["-l" + library.name]
        }
        for library in dependencies.libraries {
            arguments += library.framework ? ["-framework", library.name] : ["-l" + library.name]
        }
        func link(_ file: URL) throws {
            let canonical = file.resolvingSymlinksInPath()
            guard linked.insert(canonical).inserted else { return }
            arguments += ["-Xlinker", file.path]
            // Linking by absolute path still records a dynamic product's install name.
            guard let installName = try NativePreviewBinary.dynamicLibrary(at: file)?.identifier,
                  installName.hasPrefix("@rpath/") else { return }
            let suffix = installName.dropFirst("@rpath".count)
            if let path = [file.path, canonical.path].first(where: { $0.hasSuffix(suffix) }) {
                addRunPath(String(path.dropLast(suffix.count)))
            } else {
                addRunPath((NativePreviewStaging.frameworkBundle(containing: file) ?? file).deletingLastPathComponent().path)
            }
        }
        for file in target.dependencies.compactMap(\.outputURL) + dependencies.files { try link(file) }
        for file in inputs.files {
            guard ["o", "a", "dylib", "tbd"].contains(file.pathExtension)
                || NativePreviewStaging.frameworkBundle(containing: file)?.deletingPathExtension().lastPathComponent == file.lastPathComponent,
                FileManager.default.fileExists(atPath: file.path) else { continue }
            try link(file)
        }
        // Keep the target's @main available to the snippet, but start execution at the snippet itself.
        arguments += ["-Xlinker", "-e", "-Xlinker", "_" + entry, "-o", executable.path]
        return arguments
    }
}
