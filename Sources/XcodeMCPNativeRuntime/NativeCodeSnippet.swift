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
    func build(source: URL, selection: NativePreviewStaging.Selection, platform: NativePreviewPlatform,
               directory: URL, process: NativePreviewProcess) async throws -> Program {
        let target = selection.source
        let entry = "XcodeMCPSnippet_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let paths = CompilerPaths(target.compileCommandLine)
        let objects = try await compile(source: source, target: target, entry: entry, directory: directory, paths: paths, process: process)
        let executable = try stageResources(selection: selection, platform: platform, directory: directory)
        let driver = directory.appendingPathComponent("Driver.swift")
        try driverSource(entry: entry).write(to: driver, atomically: true, encoding: .utf8)
        let linker = try linkCommand(selection: selection, platform: platform, entry: entry, driver: driver,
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
        let module: String?
        let access: String?
        let keyword: Int?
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
                    var span: [String: Any] = ["start": item.positionAfterSkippingLeadingTrivia.utf8Offset,
                                               "end": item.endPositionBeforeTrailingTrivia.utf8Offset]
                    if let decl = item.item.as(ImportDeclSyntax.self) {
                        span["kind"] = "import"
                        span["module"] = decl.path.first?.name.text
                        span["access"] = decl.modifiers.first?.name.text
                        span["keyword"] = decl.importKeyword.positionAfterSkippingLeadingTrivia.utf8Offset
                    } else {
                        span["kind"] = item.item.is(VariableDeclSyntax.self) ? "binding" : "body"
                    }
                    spans.append(span)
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

    // SwiftSyntax includes inactive branches. Ask the original compilation which
    // import declarations are active before copying an explicit access level.
    @MainActor
    private func activeImportOffsets(_ original: [String], workingDirectory: URL?, directory: URL,
                                     process: NativePreviewProcess) async throws -> Set<Int> {
        var command = original
        let unsupported = NativePipelineRequired(reason: "Xcode could not determine the active imports for \(sourceFilePath).")
        guard let action = command.firstIndex(of: "-c"), let output = command.lastIndex(of: "-o") else { throw unsupported }
        let ast = directory.appendingPathComponent("Imports.json")
        command[action] = "-dump-ast"
        command[output + 1] = ast.path
        command += ["-dump-ast-format", "json"]
        try await invokeCompiler(command, workingDirectory: workingDirectory, directory: directory, process: process)
        guard let tree = try JSONSerialization.jsonObject(with: Data(contentsOf: ast)) as? [String: Any],
              let items = tree["items"] as? [[String: Any]] else { throw unsupported }
        return Set(try items.filter { $0["_kind"] as? String == "import_decl" }.map {
            guard let range = $0["range"] as? [String: Int], let offset = range["start"] else { throw unsupported }
            return offset
        })
    }

    @MainActor
    private func sourceText(original: String, entry: String, compiler: String, directory: URL,
                            process: NativePreviewProcess, activeImports: @MainActor () async throws -> Set<Int>) async throws -> String {
        var imports = ""
        var body = codeSnippet
        if codeSnippet.contains("import") {
            var statements = Data((original + "\n\n").utf8)
            let offset = statements.count
            statements.append(contentsOf: codeSnippet.utf8)
            let source = try await sourceItems(statements, compiler: compiler, directory: directory, process: process)
            let items = source.filter { $0.start >= offset }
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
                // Swift 6 diagnoses an implicit import if the file already imports
                // the same module at a different access level, even for a single type.
                let modules = Set(items.filter { $0.access == nil }.compactMap(\.module))
                var existing = source.filter { item in
                    item.start < offset && item.access != nil && item.module.map(modules.contains) == true
                }
                if !existing.isEmpty, original.contains("#if") {
                    let active = try await activeImports()
                    existing = existing.filter { $0.keyword.map(active.contains) == true }
                }
                for item in items.reversed() where item.access == nil {
                    if let module = item.module, let keyword = item.keyword, (item.start..<item.end).contains(keyword),
                       let access = existing.first(where: { $0.module == module })?.access {
                        declarations.insert(contentsOf: (access + " ").utf8, at: keyword)
                    }
                }
                imports = String(decoding: declarations[offset...], as: UTF8.self)
                body = String(decoding: statements[offset...], as: UTF8.self)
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
        // Xcode resolves explicit imports before the snippet can introduce additional ones.
        for index in command.indices.reversed() {
            if command[index] == "-disable-implicit-swift-modules" {
                command.remove(at: index)
            } else if command[index] == "-Xcc", command.indices.contains(index + 1),
                      ["-fno-implicit-modules", "-fno-implicit-module-maps"].contains(command[index + 1]) {
                command.removeSubrange(index...index + 1)
            }
        }
        guard let primary = command.lastIndex(of: "-primary-file"), command.indices.contains(primary + 1),
              let file = target.url(for: paths.physical(command[primary + 1])),
              file.resolvingSymlinksInPath() == source.resolvingSymlinksInPath(),
              let output = command.lastIndex(of: "-o"), command.indices.contains(output + 1) else {
            throw NativePipelineRequired(reason: "Xcode did not provide a per-file Swift compilation command for \(source.lastPathComponent).")
        }

        let replacement = directory.appendingPathComponent("Snippet.swift")
        let mapping = directory.appendingPathComponent("Snippet.json")
        let workingDirectory = target.linkerWorkingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
        let primaryPath = command[primary + 1]
        // Override only the selected source. Xcode's overlays may also map the SDK
        // and other inputs, even when the command has just one overlay.
        command += ["-vfsoverlay", mapping.path]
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
        var roots = [["type": "file", "name": primaryPath, "external-contents": replacement.path]]
        func writeMapping() throws {
            try JSONSerialization.data(withJSONObject: ["version": 0, "use-external-names": false, "roots": roots]).write(to: mapping)
        }
        try writeMapping()
        let original = try String(contentsOf: source, encoding: .utf8)
        let text = try await sourceText(original: original, entry: entry, compiler: command[0], directory: directory, process: process) {
            try original.write(to: replacement, atomically: true, encoding: .utf8)
            return try await activeImportOffsets(command, workingDirectory: workingDirectory, directory: directory, process: process)
        }
        try text.write(to: replacement, atomically: true, encoding: .utf8)
        if script != nil { command.remove(at: primary) }
        if !command.contains("-parse-as-library") { command.append("-parse-as-library") }
        let main = script.flatMap { _ in command.first { $0.hasSuffix("/main.swift") || $0 == "main.swift" } }
        var scriptInput = main == primaryPath ? replacement : script
        while true {
            do {
                try await invokeCompiler(command, workingDirectory: workingDirectory, directory: directory, process: process)
                return retained + [object]
            } catch NativeRuntimeError.invocation(let diagnostic) {
                guard let input = scriptInput, let main else {
                    throw NativeRuntimeError.invocation(diagnostic)
                }
                let copy = try await isolatedScript(diagnostic, compiler: command[0],
                    input: input, directory: directory, process: process)
                scriptInput = copy
                roots.removeAll { $0["name"] == main }
                roots.append(["type": "file", "name": main, "external-contents": copy.path])
                try writeMapping()
            }
        }
    }

    @MainActor
    private func invokeCompiler(_ command: [String], workingDirectory: URL?, directory: URL, process: NativePreviewProcess) async throws {
        let arguments = directory.appendingPathComponent("Snippet.rsp")
        let flags = command.dropFirst().map { argument in
            "\"" + argument.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        try flags.joined(separator: "\n").write(to: arguments, atomically: true, encoding: .utf8)
        _ = try await process.run(command[0], ["@" + arguments.path], directory: workingDirectory)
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
        // Isolating a binding can expose another initializer that reads it.
        // Each compile must isolate at least one previously unannotated binding.
        let annotation = "@_Concurrency.MainActor ".utf8
        let globals = items.filter { item in
            item.kind == "binding" && !bytes[item.start...].starts(with: annotation)
                && locations.contains(where: { item.start <= $0 && $0 < item.end })
        }
        guard !globals.isEmpty else { throw NativeRuntimeError.invocation(diagnostic) }
        for item in globals.reversed() { bytes.insert(contentsOf: annotation, at: item.start) }
        let copy = directory.appendingPathComponent("Script.swift")
        try bytes.write(to: copy)
        return copy
    }

    @MainActor
    private func stageResources(selection: NativePreviewStaging.Selection, platform: NativePreviewPlatform, directory: URL) throws -> URL {
        let files = FileManager.default
        for bundle in selection.source.resourceURLs {
            try files.copyItem(at: bundle, to: directory.appendingPathComponent(bundle.lastPathComponent))
        }
        guard let output = selection.host.outputURL,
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
        do { try files.copyItem(at: info, to: platform.infoURL(in: staged)) }
        catch CocoaError.fileReadNoSuchFile where product.pathExtension == "framework" {
            // A static framework can consist of just its archive and module.
        }
        return platform.executableDirectory(in: staged).appendingPathComponent(name)
    }

    @MainActor
    private func linkCommand(selection: NativePreviewStaging.Selection, platform: NativePreviewPlatform,
                             entry: String, driver: URL, objects: [URL], executable: URL, paths: CompilerPaths) throws -> [String] {
        let target = selection.source
        let compiler = target.compileCommandLine
        guard let index = compiler.firstIndex(of: "-target"), compiler.indices.contains(index + 1),
              let sdk = compiler.firstIndex(of: "-sdk"), compiler.indices.contains(sdk + 1) else {
            throw NativePipelineRequired(reason: "The Swift compilation command did not specify a target and SDK for the snippet.")
        }
        var arguments = ["--sdk", platform.sdk, "swiftc", "-target", compiler[index + 1], "-sdk", paths.physical(compiler[sdk + 1]),
            "-parse-as-library", "-module-name", entry, driver.path, "-lc++"]
        // A consuming app supplies the final link of a static target. Include its
        // libraries and objects once, excluding the archive we are recompiling.
        let owners = selection.host.outputURL == target.outputURL ? [target] : [selection.host, target]
        arguments += NativePreviewStaging.sanitizerArguments(for: owners + target.dependencies)
        if compiler.contains("-profile-generate") { arguments.append("-profile-generate") }
        let dependencies = try NativePreviewStaging.staticLinkInputs(for: target.dependencies)
        var linked = dependencies.merged.union(target.objectFiles.map { $0.resolvingSymlinksInPath() })
        var objectFiles = objects
        for owner in owners {
            if let output = owner.outputURL { linked.insert(output.resolvingSymlinksInPath()) }
            for file in owner.objectFiles where linked.insert(file.resolvingSymlinksInPath()).inserted {
                objectFiles.append(file)
            }
        }
        let fileList = driver.deletingLastPathComponent().appendingPathComponent("Snippet.LinkFileList")
        try objectFiles.map(\.path).joined(separator: "\n").write(to: fileList, atomically: true, encoding: .utf8)
        arguments += ["-Xlinker", "-filelist", "-Xlinker", fileList.path]
        var runPaths: Set<String> = ["/usr/lib/swift"]
        func addRunPath(_ path: String) {
            if runPaths.insert(path).inserted { arguments += ["-Xlinker", "-rpath", "-Xlinker", path] }
        }
        var files: [URL] = []
        for owner in owners {
            let inputs = try owner.linkedInputs()
            files += inputs.files
            let flags = inputs.arguments.map(\.value)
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
                    if let output = owner.outputURL, path.hasPrefix("@loader_path/") || path.hasPrefix("@executable_path/") {
                        let relative = path.drop(while: { $0 != "/" }).dropFirst()
                        addRunPath(output.deletingLastPathComponent().appendingPathComponent(String(relative)).standardizedFileURL.path)
                    }
                } else if ["-force_load", "-weak_library"].contains(flag), flags.indices.contains(index + 1),
                          let file = owner.url(for: flags[index + 1]), linked.insert(file.resolvingSymlinksInPath()).inserted {
                    arguments += ["-Xlinker", flag, "-Xlinker", file.path]
                }
            }
            for path in owner.searchPaths(in: owner.compileCommandLine) + owner.searchPaths(in: flags) {
                let physical = paths.physical(path.url.path)
                arguments += [path.argument, physical]
                addRunPath(physical)
            }
            for library in inputs.libraries {
                if let file = library.file, !linked.insert(file.resolvingSymlinksInPath()).inserted { continue }
                arguments += library.framework ? ["-framework", library.name] : ["-l" + library.name]
            }
        }
        for path in dependencies.searchPaths {
            let physical = paths.physical(path.url.path)
            arguments += [path.argument, physical]
            addRunPath(physical)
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
        for file in files {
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
