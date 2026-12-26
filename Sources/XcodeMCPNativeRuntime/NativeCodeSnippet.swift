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

    // The native playground action can leave the summary empty and record
    // the interruption only in this request's diagnostic file.
    static func nativeError(_ fields: [String: JSONValue], in directory: URL) -> JSONValue {
        guard fields["summary"] == .string(""), case .string(let path) = fields["detailsPath"] else { return .object(fields) }
        let file = URL(filePath: path).resolvingSymlinksInPath()
        guard file.deletingLastPathComponent().path == directory.resolvingSymlinksInPath().path,
              let details = try? Data(contentsOf: file, options: .mappedIfSafe),
              details.range(of: Data("PreviewsServices.XPCError.Kind.connectionInterrupted".utf8)) != nil else { return .object(fields) }
        var fields = fields
        fields["summary"] = .string("The connection to Xcode’s preview service was interrupted while running the snippet.")
        return .object(fields)
    }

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
        var target = selection.source
        // Nested response files can name the original build's diagnostics and
        // dependency outputs. Filter the expanded command before compiling.
        target.compileCommandLine = try target.expandedCommand(target.compileCommandLine)
        let selection = NativePreviewStaging.Selection(source: target, host: selection.host, dependencyTargets: selection.dependencyTargets)
        let entry = "XcodeMCPSnippet_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let paths = CompilerPaths(target.compileCommandLine)
        var replacement = try await compile(source: source, target: target, entry: entry, directory: directory, paths: paths, process: process)
        if let output = target.outputURL, selection.host.outputURL != output,
           try NativePreviewBinary.file(at: output, architecture: target.architecture)?.header.fileType == .object,
           try selection.host.linksProduct(at: output) {
            replacement = try await partialLink(target, output: output, replacing: replacement, directory: directory,
                sdk: platform.sdk, process: process)
        }
        let executable = try stageResources(selection: selection, platform: platform, directory: directory)
        let driver = directory.appendingPathComponent("Driver.swift")
        try driverSource(entry: entry).write(to: driver, atomically: true, encoding: .utf8)
        let archive = try await makeArchive(for: selection, replacement: replacement, directory: directory, sdk: platform.sdk, process: process)
        let link = try linkCommand(selection: selection, platform: platform, entry: entry, driver: driver,
            replacement: replacement, archive: archive, executable: executable, paths: paths)
        _ = try await process.run("/usr/bin/xcrun", link.arguments, directory: directory)
        if let output = target.outputURL {
            // Resolve the load commands of the finished executable. Its direct
            // inputs can load more libraries from other targets' build directories.
            let app = NativePreviewStaging.productBundle(containing: executable) ?? directory
            let dependencies = try NativePreviewStaging.frameworkDependencies(for: [target],
                targets: selection.dependencyTargets, platform: platform, in: app,
                linkedImages: [output.resolvingSymlinksInPath(): link.image], nativeApp: app,
                originalExecutableDirectory: selection.host.outputURL?.deletingLastPathComponent())
            try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: app)
            let entitlements = platform.isSimulator ? nil : try NativePreviewEntitlements.executableEntitlements(for: selection.host)
            try await NativePreviewStaging.relocateFrameworkDependencies(dependencies, in: app, executable: executable,
                entitlements: entitlements, process: process)
        }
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
                        if decl.modifiers.isEmpty && !decl.attributes.contains(where: {
                            $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "_implementationOnly"
                        }) {
                            span["module"] = decl.path.first?.name.text
                            span["keyword"] = decl.importKeyword.positionAfterSkippingLeadingTrivia.utf8Offset
                        }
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

    @MainActor
    private func sourceText(original: String, entry: String, compiler: [String], directory: URL,
                            process: NativePreviewProcess) async throws -> (text: String, imports: [SourceItem]) {
        var implicitImports: [SourceItem] = []
        var imports = ""
        var body = compiler.contains("-disable-implicit-concurrency-module-import") ? "import _Concurrency\n" + codeSnippet : codeSnippet
        if body.contains("import") {
            var statements = Data((original + "\n\n").utf8)
            let offset = statements.count
            statements.append(contentsOf: body.utf8)
            let source = try await sourceItems(statements, compiler: compiler[0], directory: directory, process: process)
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
                implicitImports = items.filter { $0.keyword != nil }
                imports = String(decoding: declarations[offset...], as: UTF8.self)
                body = String(decoding: statements[offset...], as: UTF8.self)
            }
        }
        // A partial link can localize private externs before the driver is
        // linked. Export only the temporary entry as SPI for that driver.
        let text = """
        \(original)

        \(imports)
        @_silgen_name("\(entry)_body")
        @_spi(XcodeMCP) @_Concurrency.MainActor public func \(entry)_body() async throws {
        \(body)
        }

        """
        return (text, implicitImports)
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
            // A run-loop stop during suspension does not finish the snippet.
            while true { CFRunLoopRun() }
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

    private struct Replacement {
        let object: URL
        let originals: Set<URL>
        var isPartialLink = false
    }

    @MainActor
    private func compile(source: URL, target: NativePreviewBuild.Target, entry: String, directory: URL,
                         paths: CompilerPaths, process: NativePreviewProcess) async throws -> Replacement {
        var command = target.compileCommandLine
        func fileList(_ operand: String) throws -> [String] {
            let physical = paths.physical(operand)
            let url = target.url(for: physical) ?? URL(filePath: physical)
            return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        }
        // Preview commands can also write dependency files and other outputs for
        // the original build. Only the selected source's object is needed here.
        let auxiliaryOutputs: Set<String> = [
            "-serialize-diagnostics-path", "-supplementary-output-file-map", "-index-store-path", "-index-unit-output-path",
            "-index-unit-output-path-filelist", "-ir-output-path", "-sil-output-path", "-stats-output-dir", "-scanner-output-dir",
            "-save-optimization-record-path", "-save-optimization-record-passes", "-dump-api-path", "-dump-migration-states-dir",
            "-pch-output-dir",
        ]
        for index in command.indices.reversed() {
            let option = command[index]
            if option == "-primary-filelist", command.indices.contains(index + 1) {
                let primaries = try fileList(command[index + 1])
                if primaries.count == 1, let input = primaries.first {
                    command[index] = "-primary-file"
                    command[index + 1] = input
                }
            } else if option == "-output-filelist" {
                // The single output is replaced below. Never write into Xcode's file list.
                command[index] = "-o"
            } else if command.indices.contains(index + 1),
               auxiliaryOutputs.contains(option) || (option.hasPrefix("-emit-") && (option.hasSuffix("-path") || option.hasSuffix("-dir"))) {
                command.removeSubrange(index...index + 1)
            } else if option == "-emit-localized-strings" || option == "-save-optimization-record"
                        || option.hasPrefix("-save-optimization-record=") {
                command.remove(at: index)
            } else if option == "-disable-implicit-swift-modules" {
                // The snippet can introduce imports outside Xcode's explicit module graph.
                command.remove(at: index)
            } else if command[index] == "-Xcc", command.indices.contains(index + 1),
                      ["-fno-implicit-modules", "-fno-implicit-module-maps"].contains(command[index + 1]) {
                command.removeSubrange(index...index + 1)
            }
        }
        guard !command.contains("-primary-filelist"),
              let primary = command.firstIndex(of: "-primary-file"), primary == command.lastIndex(of: "-primary-file"),
              command.indices.contains(primary + 1),
              let file = target.url(for: paths.physical(command[primary + 1])),
              file.resolvingSymlinksInPath() == source.resolvingSymlinksInPath(),
              let output = command.firstIndex(of: "-o"), output == command.lastIndex(of: "-o"), command.indices.contains(output + 1) else {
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
        let inputs: Set<URL>
        if script != nil { inputs = swiftFiles }
        else if swiftFiles.contains(source) { inputs = [source] }
        else {
            let canonical = source.resolvingSymlinksInPath()
            inputs = swiftFiles.filter { $0.resolvingSymlinksInPath() == canonical }
        }
        let originals = target.objects.filter { !$0.sources.isDisjoint(with: inputs) }
        guard !originals.isEmpty, originals.count == inputs.count else {
            throw NativePipelineRequired(reason: "Xcode did not identify the compiled objects for \(source.lastPathComponent).")
        }
        let object = directory.appendingPathComponent("Snippet.o")
        command[output + 1] = object.path
        let original = try String(contentsOf: source, encoding: .utf8)
        let generated = try await sourceText(original: original, entry: entry, compiler: command,
            directory: directory, process: process)
        let main: String?
        if script != nil {
            let sources: [String]
            if let list = command.firstIndex(of: "-filelist"), command.indices.contains(list + 1) {
                // The list already includes the primary file. Swift rejects a
                // positional source alongside it when compiling the whole script.
                sources = try fileList(command[list + 1])
                command.removeSubrange(primary...primary + 1)
            } else {
                command.remove(at: primary)
                sources = command
            }
            main = sources.first { $0.hasSuffix("/main.swift") || $0 == "main.swift" }
        } else { main = nil }
        if !command.contains("-parse-as-library") { command.append("-parse-as-library") }
        var explicitImports: [String: String] = [:]
        var scriptInput: URL?
        var roots = [[String: String]]()
        while true {
            if scriptInput == nil {
                var text = Data(generated.text.utf8)
                for item in generated.imports.reversed() {
                    if let module = item.module, let access = explicitImports[module],
                       let keyword = item.keyword, (item.start..<item.end).contains(keyword) {
                        text.insert(contentsOf: (access + " ").utf8, at: keyword)
                    }
                }
                try text.write(to: replacement)
                roots = [["type": "file", "name": primaryPath, "external-contents": replacement.path]]
                scriptInput = main == primaryPath ? replacement : script
            }
            try JSONSerialization.data(withJSONObject: ["version": 0, "use-external-names": false, "roots": roots]).write(to: mapping)
            do {
                try await process.runCompiler(command, responseFile: directory.appendingPathComponent("Snippet.rsp"),
                    directory: workingDirectory)
                return Replacement(object: object, originals: Set(originals.map { $0.file.resolvingSymlinksInPath() }))
            } catch NativeRuntimeError.invocation(let diagnostic) {
                if !generated.imports.isEmpty {
                    let levels = importModifiers(diagnostic, original: original, imports: generated.imports)
                    if levels.keys.contains(where: { explicitImports[$0] == nil }) {
                        explicitImports.merge(levels) { current, _ in current }
                        scriptInput = nil
                        continue
                    }
                }
                guard let input = scriptInput, let main else {
                    throw NativeRuntimeError.invocation(diagnostic)
                }
                let copy = try await isolatedScript(diagnostic, compiler: command[0],
                    input: input, directory: directory, process: process)
                scriptInput = copy
                roots.removeAll { $0["name"] == main }
                roots.append(["type": "file", "name": main, "external-contents": copy.path])
            }
        }
    }

    // Only the compiler sees which imports are active across source files. In the
    // same file, Swift diagnoses the weaker declaration, which can be either one
    // when the target enables InternalImportsByDefault.
    private func importModifiers(_ diagnostic: String, original: String, imports: [SourceItem]) -> [String: String] {
        let modules = Set(imports.compactMap(\.module))
        var levels: [String: String] = [:]
        for match in diagnostic.matches(of: /: error: ambiguous implicit access level for import of '([^']+)'/) {
            let module = String(match.1)
            if modules.contains(module) { levels[module] = "private" }
        }
        for match in diagnostic.matches(of: /: error: '([^']+)' inconsistently imported as implementation-only/) {
            let module = String(match.1)
            if modules.contains(module) { levels[module] = "@_implementationOnly" }
        }
        let originalLines = original.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        let conflict = /:(\d+):\d+: (?:error|warning): module '([^']+)' is imported as '([a-z]+)' from the same file; this '([a-z]+)' access level/
        for match in diagnostic.matches(of: conflict) {
            let module = String(match.2)
            guard modules.contains(module), let line = Int(match.1) else { continue }
            levels[module] = line <= originalLines ? String(match.4) : String(match.3)
        }
        return levels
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
        // A hashbang is valid only in script mode. Keep source offsets intact.
        let hasHashbang = bytes.starts(with: "#!".utf8)
        if hasHashbang { bytes.replaceSubrange(0..<2, with: "//".utf8) }
        // Isolating a binding can expose another initializer that reads it.
        let annotation = "@_Concurrency.MainActor ".utf8
        let globals = items.filter { item in
            item.kind == "binding" && !bytes[item.start...].starts(with: annotation)
                && locations.contains(where: { item.start <= $0 && $0 < item.end })
        }
        guard hasHashbang || !globals.isEmpty else { throw NativeRuntimeError.invocation(diagnostic) }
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
        let executableDirectory = platform.executableDirectory(in: staged)
        try files.createDirectory(at: executableDirectory, withIntermediateDirectories: true)
        if product.pathExtension != "framework" {
            // Dependencies of linked libraries can use @executable_path. Preserve
            // the app's layout around a new executable, including embedded libraries.
            let executable = bundle.executableURL?.lastPathComponent ?? name
            let binaries = platform.executableDirectory(in: product)
            func copyContents(from original: URL, to copy: URL, excluding omitted: String) throws {
                for item in try files.contentsOfDirectory(at: original, includingPropertiesForKeys: nil)
                    where item.lastPathComponent != omitted && item.lastPathComponent != "_CodeSignature" {
                    try files.copyItem(at: item, to: copy.appendingPathComponent(item.lastPathComponent))
                }
            }
            if !platform.isSimulator {
                try copyContents(from: binaries.deletingLastPathComponent(), to: executableDirectory.deletingLastPathComponent(),
                    excluding: binaries.lastPathComponent)
            }
            try copyContents(from: binaries, to: executableDirectory, excluding: executable)
            return executableDirectory.appendingPathComponent(executable)
        }
        let stagedResources = platform.resourcesDirectory(in: staged)
        try files.createDirectory(at: stagedResources, withIntermediateDirectories: true)
        if files.fileExists(atPath: resources.path) {
            for item in try files.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil) {
                if item.lastPathComponent == "_CodeSignature" || item.lastPathComponent == name
                    || item.lastPathComponent == "Info.plist" || item.pathExtension == "dylib" { continue }
                try files.copyItem(at: item, to: stagedResources.appendingPathComponent(item.lastPathComponent))
            }
        }
        do { try files.copyItem(at: resources.appendingPathComponent("Info.plist"), to: platform.infoURL(in: staged)) }
        catch CocoaError.fileReadNoSuchFile {
            // A static framework can consist of just its archive and module.
        }
        return executableDirectory.appendingPathComponent(name)
    }

    // A relocatable link resolves symbols and can incorporate force-loaded
    // members before the consuming app sees any of its own archives.
    @MainActor
    private func partialLink(_ target: NativePreviewBuild.Target, output: URL, replacing replacement: Replacement,
                             directory: URL, sdk: String, process: NativePreviewProcess) async throws -> Replacement {
        let file = directory.appendingPathComponent("Partial.o")
        var inserted = false
        let command = try NativePreviewStaging.stagedLinkCommand(target, arguments: target.linkedInputs().arguments,
            output: file, directory: directory) { path in
            guard let original = target.url(for: path), replacement.originals.contains(original.resolvingSymlinksInPath()) else {
                return path
            }
            guard !inserted else { return nil }
            inserted = true
            return replacement.object.path
        }
        guard inserted else {
            throw NativePipelineRequired(reason: "Xcode did not identify the snippet's input to \(target.buildableName).")
        }
        try await process.runCompiler(command, responseFile: directory.appendingPathComponent("Partial.rsp"), sdk: sdk,
            directory: target.linkerWorkingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) })
        return Replacement(object: file, originals: [output.resolvingSymlinksInPath()], isPartialLink: true)
    }

    private struct Archive {
        let original: URL
        let file: URL
        let members: Set<URL>
        let searchPath: (argument: String, url: URL)
    }

    // Keep unreferenced members lazy unless the host explicitly loads them.
    // Swift autolink directives must find the same archive as explicit inputs.
    @MainActor
    private func makeArchive(for selection: NativePreviewStaging.Selection, replacement: Replacement, directory: URL, sdk: String,
                             process: NativePreviewProcess) async throws -> Archive? {
        let target = selection.source
        guard let output = target.outputURL,
              try NativePreviewBinary.isStaticArchive(at: output, architecture: target.architecture) else { return nil }
        let root = directory.appendingPathComponent("Archive", isDirectory: true)
        let framework = NativePreviewStaging.frameworkBundle(containing: output)
        let parent = framework.map { root.appendingPathComponent($0.lastPathComponent, isDirectory: true) } ?? root
        let file = parent.appendingPathComponent(output.lastPathComponent)
        let members = try NativePreviewStaging.mergedInputs(of: target, includeArchives: true)
        // A consumer may link some or all objects directly. Including them
        // in the archive again would define their symbols twice with -all_load.
        var direct: Set<URL> = []
        var linksArchive = true
        if selection.host.outputURL != output {
            let hostFiles = Set(try selection.host.linkedInputs().files.map { $0.resolvingSymlinksInPath() })
            let shared = hostFiles.intersection(members)
            let objects = try shared.filter { try !NativePreviewBinary.isStaticArchive(at: $0, architecture: target.architecture) }
            linksArchive = objects.isEmpty || hostFiles.contains(output.resolvingSymlinksInPath())
            // A force-loaded product can still supply members that an earlier
            // archive reference didn't load. Direct-object links have no such product.
            direct = linksArchive ? objects : shared
        }
        var inputs: [String] = []
        var inserted = !direct.isDisjoint(with: replacement.originals)
        for member in members where !direct.contains(member) {
            if replacement.originals.contains(member) {
                if !inserted { inputs.append(replacement.object.path) }
                inserted = true
            } else { inputs.append(member.path) }
        }
        if !inserted { inputs.append(replacement.object.path) }
        guard !inputs.isEmpty else { return nil }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var command = ["libtool", "-static", "-arch_only", target.architecture]
        // libtool synthesizes an autolink member for these references. A
        // consumer of individual objects supplies its own dependencies.
        let flags = linksArchive ? target.linkCommandLine : []
        for (index, flag) in flags.enumerated() {
            if flag.hasPrefix("-ref-l") || flag == "-encode_sdk_libraries_as_references" {
                command.append(flag)
            } else if flag == "-ref-framework" || flag == "-syslibroot", flags.indices.contains(index + 1) {
                command += [flag, flags[index + 1]]
            }
        }
        command += inputs + ["-o", file.path]
        try await process.runCompiler(command, responseFile: directory.appendingPathComponent("Archive.rsp"), sdk: sdk,
            directory: target.linkerWorkingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) })
        return Archive(original: output.resolvingSymlinksInPath(), file: file, members: Set(members),
            searchPath: (framework == nil ? "-L" : "-F", root))
    }

    @MainActor
    private func linkCommand(selection: NativePreviewStaging.Selection, platform: NativePreviewPlatform,
                             entry: String, driver: URL, replacement: Replacement, archive: Archive?, executable: URL,
                             paths: CompilerPaths) throws -> (arguments: [String], image: NativePreviewStaging.LinkedPreviewImage) {
        let target = selection.source
        let compiler = target.compileCommandLine
        guard let index = compiler.firstIndex(of: "-target"), compiler.indices.contains(index + 1),
              let sdk = compiler.firstIndex(of: "-sdk"), compiler.indices.contains(sdk + 1) else {
            throw NativePipelineRequired(reason: "The Swift compilation command did not specify a target and SDK for the snippet.")
        }
        var driverArguments = ["--sdk", platform.sdk, "swiftc", "-target", compiler[index + 1], "-sdk", paths.physical(compiler[sdk + 1]),
            "-parse-as-library", "-module-name", entry, driver.path, "-lc++"]
        // A static target's consumer supplies its final link.
        let owners = selection.host.outputURL == target.outputURL ? [target] : [selection.host, target]
        driverArguments += NativePreviewStaging.sanitizerArguments(for: owners + target.dependencies)
        if compiler.contains("-profile-generate") { driverArguments.append("-profile-generate") }
        let staticTargets = replacement.isPartialLink ? [target] + target.dependencies : target.dependencies
        let dependencies = try NativePreviewStaging.staticLinkInputs(for: staticTargets)
        var linked = dependencies.merged.union(replacement.originals)
        // Object descriptions include constituents of relocatable products.
        // Replay only direct inputs, substituting the new object once.
        for owner in owners {
            if let output = owner.outputURL { linked.insert(output.resolvingSymlinksInPath()) }
        }
        var arguments: [String] = []
        func insertReplacement() {
            if linked.insert(replacement.object).inserted { arguments.append(replacement.object.path) }
        }
        var runPaths: Set<String> = ["/usr/lib/swift"]
        func addRunPath(_ path: String) {
            if runPaths.insert(path).inserted { arguments += ["-rpath", path] }
        }
        var searchPaths: Set<String> = []
        var imagePaths: [(framework: Bool, url: URL)] = []
        func addSearchPath(_ path: (argument: String, url: URL)) {
            let physical = paths.physical(path.url.path)
            let option = path.argument == "-L" ? "-L" : "-F"
            if searchPaths.insert(option + physical).inserted {
                arguments += [option, physical]
                imagePaths.append((option == "-F", URL(filePath: physical)))
            }
            addRunPath(physical)
        }
        var libraries: [URL] = []
        func locate(_ file: URL) throws {
            if try NativePreviewBinary.isDynamicLibrary(at: file, architecture: target.architecture) {
                libraries.append(file)
            }
        }
        if let archive { addSearchPath(archive.searchPath) }
        var linkedArchive = false
        // Xcode's preview link description can omit the main executable's
        // Simulator sections, especially when the app code lives in a debug dylib.
        var simulatorSections: [String: Data] = [:]
        if platform.isSimulator, let output = selection.host.outputURL,
           let product = NativePreviewStaging.productBundle(containing: output), let original = Bundle(url: product)?.executableURL {
            simulatorSections = try NativePreviewEntitlements.simulatorSections(in: original, architecture: target.architecture)
        }
        for owner in owners {
            if replacement.isPartialLink, owner.outputURL == target.outputURL { continue }
            let inputs = try owner.linkedInputs()
            let flags = inputs.arguments.map(\.value)
            if flags.contains("-link-objc-runtime") || flags.contains("-fobjc-link-runtime") {
                driverArguments += ["-Xclang-linker", "-fobjc-link-runtime"]
            }
            for (index, flag) in flags.enumerated() {
                if ["-ObjC", "-all_load", "-noall_load", "-dead_strip", "-dead_strip_dylibs",
                    "-search_dylibs_first", "-search_paths_first", "-export_dynamic", "-no_exported_symbols"].contains(flag) {
                    arguments += [flag]
                } else if flag == "-rdynamic" {
                    // Clang translates this driver option before invoking ld.
                    arguments.append("-export_dynamic")
                } else if ["-u", "-exported_symbol", "-unexported_symbol"].contains(flag), flags.indices.contains(index + 1) {
                    arguments += [flag, flags[index + 1]]
                } else if ["-exported_symbols_list", "-unexported_symbols_list"].contains(flag),
                          flags.indices.contains(index + 1), let list = owner.url(for: flags[index + 1]) {
                    arguments += [flag, paths.physical(list.path)]
                } else if flag == "-sectcreate", flags.indices.contains(index + 3),
                          let file = owner.url(for: flags[index + 3]) {
                    if flags[index + 1] == "__TEXT" { simulatorSections[flags[index + 2]] = nil }
                    arguments += [flag, flags[index + 1], flags[index + 2], paths.physical(file.path)]
                } else if flag == "-sectalign", flags.indices.contains(index + 3) {
                    arguments += flags[index...index + 3]
                } else if flag == "-alias", flags.indices.contains(index + 2) {
                    // Xcode's debug dylib entry point belongs to the app launcher.
                    if flags[index + 2] != "___debug_main_executable_dylib_entry_point" {
                        arguments += [flag, flags[index + 1], flags[index + 2]]
                    }
                } else if flag == "-alias_list", flags.indices.contains(index + 1),
                          let aliases = owner.url(for: flags[index + 1]) {
                    arguments += [flag, aliases.path]
                } else if flag == "-rpath", flags.indices.contains(index + 1) {
                    let path = paths.physical(flags[index + 1])
                    addRunPath(path)
                    if let output = owner.outputURL, path.hasPrefix("@loader_path/") || path.hasPrefix("@executable_path/") {
                        let relative = path.drop(while: { $0 != "/" }).dropFirst()
                        addRunPath(output.deletingLastPathComponent().appendingPathComponent(String(relative)).standardizedFileURL.path)
                    }
                }
            }
            for path in owner.searchPaths(in: flags) { addSearchPath(path) }
            // Exclude replaced products and inputs contributed by a previous target.
            // Leave repeated references within the original command for ld to resolve.
            if let archive, owner.outputURL == target.outputURL {
                linked.formUnion(archive.members)
                continue
            }
            let previouslyLinked = linked
            for item in inputs.items {
                let path = item.file?.resolvingSymlinksInPath()
                if let archive, path == archive.original {
                    switch item {
                    case .file(_, let option):
                        if let option { arguments.append(option) }
                        arguments.append(archive.file.path)
                    case .library(let library):
                        arguments += library.linkerArguments
                    }
                    linkedArchive = true
                    continue
                }
                if let path, replacement.originals.contains(path) {
                    insertReplacement()
                    continue
                }
                if let path, previouslyLinked.contains(path) { continue }
                switch item {
                case .file(let file, let option):
                    if let option { arguments.append(option) }
                    else {
                        var directory: ObjCBool = false
                        guard unsafe FileManager.default.fileExists(atPath: file.path, isDirectory: &directory), !directory.boolValue,
                              try ["o", "a", "dylib", "tbd", "bc"].contains(file.pathExtension)
                                || NativePreviewBinary.isStaticLibrary(at: file, architecture: target.architecture)
                                || NativePreviewBinary.isDynamicLibrary(at: file, architecture: target.architecture) else { continue }
                    }
                    arguments.append(file.path)
                case .library(let library):
                    arguments += library.linkerArguments
                }
                if let file = item.file, let path, linked.insert(path).inserted { try locate(file) }
            }
        }
        if let archive {
            if !linkedArchive { arguments.append(archive.file.path) }
        } else { insertReplacement() }
        for (name, data) in simulatorSections.sorted(by: { $0.key < $1.key }) {
            let section = driver.deletingLastPathComponent().appendingPathComponent(name)
            try data.write(to: section)
            arguments += ["-sectcreate", "__TEXT", name, section.path]
        }
        for owner in owners {
            for path in owner.searchPaths(in: owner.compileCommandLine) { addSearchPath(path) }
        }
        for path in dependencies.searchPaths { addSearchPath(path) }
        for library in dependencies.libraries { arguments += library.linkerArguments }
        func link(_ file: URL) throws {
            guard linked.insert(file.resolvingSymlinksInPath()).inserted else { return }
            arguments += [file.path]
            try locate(file)
        }
        for file in target.dependencies.compactMap(\.outputURL) + dependencies.files { try link(file) }
        // Keep the target's @main available to the snippet, but start execution at the snippet itself.
        arguments += ["-e", "_" + entry, "-headerpad_max_install_names"]
        // Swift expands its response files before starting Clang. Pass the file
        // through both drivers so only ld expands the full list of inputs.
        let response = driver.deletingLastPathComponent().appendingPathComponent("Link.rsp")
        try NativePreviewBuildInputs.writeResponseArguments(arguments, to: response, syntax: .llvmGNU)
        driverArguments += ["-Xclang-linker", "-Wl,@" + response.lastPathComponent, "-o", executable.path]
        return (driverArguments, .init(url: executable, searchPaths: imagePaths, linkInputs: libraries))
    }
}
