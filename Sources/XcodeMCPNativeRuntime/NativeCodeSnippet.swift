import Foundation
import MachOKit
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
    static func nativeSummary(_ summary: String, detailsPath: JSONValue?, in directory: URL) -> String {
        guard summary.isEmpty, case .string(let path) = detailsPath else { return summary }
        let file = URL(filePath: path).resolvingSymlinksInPath()
        guard file.deletingLastPathComponent().path == directory.resolvingSymlinksInPath().path,
              let details = try? Data(contentsOf: file, options: .mappedIfSafe),
              details.range(of: Data("PreviewsServices.XPCError.Kind.connectionInterrupted".utf8)) != nil else { return summary }
        return "The connection to Xcode’s preview service was interrupted while running the snippet."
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

    struct StaleConsumer: Error, CustomStringConvertible {
        let target: String
        let host: String
        let revision: NativePreviewProductSignature

        var description: String {
            "The Swift sources for \(target) changed after the build used by \(host). Rebuild the library and its callers from the saved sources before retrying."
        }
    }

    @MainActor
    func build(source: URL, selection: NativePreviewStaging.Selection, platform: NativePreviewPlatform,
               directory: URL, session: NativePreviewSession, process: NativePreviewProcess,
               previousRevision: NativePreviewProductSignature? = nil) async throws -> Program {
        var target = selection.source
        // Nested response files can name the original build's diagnostics and
        // dependency outputs. Filter the expanded command before compiling.
        target.compilerCommand.arguments = try target.expandedCommand(target.compilerCommand.arguments, in: target.compilerCommand.workingDirectory)
        var selection = selection
        selection.source = target
        let entry = "XcodeMCPSnippet_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let paths = NativePreviewBuildInputs.CompilerPaths(target.compilerCommand.arguments)
        let swiftFiles = target.sourceFiles.filter { $0.pathExtension == "swift" }
        let sources = try await NativePreviewInputSnapshot.capture(roots: Array(swiftFiles))
        // A save during the build can change a type's layout after its callers
        // were compiled. An incremental build may even reuse the old product.
        let linked = try? target.outputURL?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let changed = (selection.buildStartedAt ?? linked).map { !sources.predates($0) } ?? false
        let backdated = linked.map { sources.hasChangesWithPreservedModificationDates(since: $0) } ?? false
        // A temporary archive cannot update the layout compiled into its clients.
        if selection.host.outputURL != target.outputURL {
            if backdated {
                throw NativeRuntimeError.invocation("The Swift sources for \(target.buildableName) changed without a newer modification date. Save the changed files again or rebuild \(selection.host.buildableName) and its dependencies before retrying.")
            }
            if changed {
                // A build phase may regenerate identical Swift on every build.
                let revision = try await NativePreviewProductSignature.contents(of: swiftFiles)
                if revision != previousRevision {
                    throw StaleConsumer(target: target.buildableName, host: selection.host.buildableName, revision: revision)
                }
            }
        }
        var replacement = try await compile(source: source, target: target, entry: entry, directory: directory,
            swiftFiles: swiftFiles, rebuild: (changed || backdated) && swiftFiles.count > 1,
            session: session, paths: paths, process: process)
        // The build graph lists the containing products from the source out
        // to the consumer. Feed each temporary product into the next link.
        for product in [target] + selection.intermediates {
            guard let output = product.outputURL else { continue }
            let original = output.resolvingSymlinksInPath()
            let stage = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            if try NativePreviewBinary.isStaticArchive(at: output, architecture: product.architecture) {
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
                let archive = try await makeArchive(for: product, output: output, selection: selection,
                    replacement: replacement, directory: stage, sdk: platform.sdk, process: process)
                replacement.archives[original] = archive
                replacement.files[original] = archive.file
                replacement.files.merge(archive.restored) { first, _ in first }
            } else if output != selection.host.outputURL,
                      try NativePreviewBinary.file(at: output, architecture: product.architecture)?.header.fileType == .object,
                      try (selection.intermediates + [selection.host]).contains(where: { try $0.linksProduct(at: output) }) {
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
                let partial = try await partialLink(product, replacing: replacement, directory: stage,
                    sdk: platform.sdk, process: process)
                replacement.files[original] = partial.object
                replacement.partialTraces[original] = partial.trace
            }
        }
        let inputs = try selection.host.linkedInputs()
        let loaderFile = inputs.bundleLoader?.resolvingSymlinksInPath()
        let loader = try await bundleLoader(loaderFile, selection: selection,
            directory: directory, sdk: platform.sdk, process: process)
        let hostOutput = loaderFile ?? selection.host.outputURL
        let entitlements = try NativePreviewEntitlements.executableEntitlements(for: hostOutput,
            architecture: target.architecture, platform: platform)
        let executable = try stageResources(source: target, hostOutput: hostOutput, platform: platform, directory: directory)
        let plugin = try stagePlugin(for: selection.host, platform: platform, directory: directory)
        let driver = directory.appendingPathComponent("Driver.swift")
        try driverSource(entry: entry, plugin: plugin != nil).write(to: driver, atomically: true, encoding: .utf8)
        let image = try await linkSnippet(selection: selection, hostInputs: inputs, loader: loader,
            platform: platform, simulatorSections: entitlements?.simulatorSections ?? [:], entry: entry, driver: driver,
            replacement: replacement, executable: executable, plugin: plugin, paths: paths, process: process)
        var environment = NativePreviewStaging.executionEnvironment(["XCODE_RUNNING_FOR_PREVIEWS": "1"], in: directory)
        if let output = target.outputURL {
            // Resolve the load commands of the finished executable. Its direct
            // inputs can load more libraries from other targets' build directories.
            let app = NativePreviewStaging.productBundle(containing: executable) ?? directory
            let dependencies = try NativePreviewStaging.frameworkDependencies(for: [target],
                targets: selection.dependencyTargets, platform: platform, in: app,
                linkedImages: [output.resolvingSymlinksInPath(): image], nativeApp: app, executable: executable,
                originalExecutableDirectory: hostOutput?.deletingLastPathComponent())
            try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: app)
            try await NativePreviewStaging.relocateFrameworkDependencies(dependencies, in: app, executable: executable,
                entitlements: entitlements?.signed, process: process)
            if plugin != nil, !dependencies.sanitizerRuntimes.isEmpty {
                // Sanitizer interceptors must be installed before the launcher
                // reaches main. Use the same images that the bundle will load.
                environment["DYLD_INSERT_LIBRARIES"] = dependencies.sanitizerRuntimes.map(\.path).joined(separator: ":")
            }
        }
        guard try await sources.matchesCurrentFiles() else {
            throw NativeRuntimeError.invocation("The Swift sources for \(target.buildableName) changed while compiling the snippet. Save your changes and try again.")
        }
        try Task.checkCancellation()

        if !target.resourceURLs.isEmpty { environment["PACKAGE_RESOURCE_BUNDLE_PATH"] = directory.path }
        return Program(executable: executable, environment: environment)
    }

    private struct SourceItem: Decodable {
        let kind: String
        let start: Int
        let end: Int
        let module: String?
        let keyword: Int?
        let file: String
        let line: Int
        let column: Int
        let endLine: Int
        let endColumn: Int

        // The first diagnostic can include the compiler's exit status, and
        // #sourceLocation can replace both the file name and the line number.
        func contains(_ prefix: Substring, line: Substring, column: Substring) -> Bool {
            guard prefix == file || prefix.hasSuffix("/" + file) || prefix.hasSuffix(": " + file),
                  let line = Int(line), let column = Int(column) else { return false }
            return (self.line, self.column) <= (line, column) && (line, column) < (endLine, endColumn)
        }
    }

    private struct ParsedSource: Decodable {
        let items: [SourceItem]
        let file: String
        let line: Int
        let presumedLine: Int
    }

    // Use the selected toolchain's parser. Only file-scope items and #if branches
    // participate, so text inside strings, comments and function bodies stays intact.
    @MainActor
    private func sourceItems(_ bytes: Data, fileName: String, compiler: String, directory: URL,
                             process: NativePreviewProcess, offset: Int = 0) async throws -> ParsedSource {
        let parser = """
        import Foundation
        import SwiftParser
        import SwiftSyntax

        let syntax = Parser.parse(source: try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8))
        let locations = SourceLocationConverter(fileName: CommandLine.arguments[2], tree: syntax)
        var spans = [[String: Any]]()
        func classify(_ items: CodeBlockItemListSyntax) {
            for item in items {
                if let config = item.item.as(IfConfigDeclSyntax.self) {
                    for clause in config.clauses {
                        if case .statements(let items) = clause.elements { classify(items) }
                    }
                } else {
                    let start = locations.location(for: item.positionAfterSkippingLeadingTrivia)
                    let end = locations.location(for: item.endPositionBeforeTrailingTrivia)
                    var span: [String: Any] = ["start": start.offset, "end": end.offset, "file": start.presumedFile,
                                               "line": start.presumedLine, "column": start.column,
                                               "endLine": end.presumedLine, "endColumn": end.column]
                    if let decl = item.item.as(ImportDeclSyntax.self) {
                        span["kind"] = "import"
                        span["module"] = decl.path.first?.name.text
                        if decl.modifiers.isEmpty && !decl.attributes.contains(where: {
                            $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "_implementationOnly"
                        }) {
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
        let origin = locations.location(for: AbsolutePosition(utf8Offset: \(offset)))
        let result: [String: Any] = ["items": spans, "file": origin.presumedFile, "line": origin.line,
                                     "presumedLine": origin.presumedLine]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
        """
        let input = directory.appendingPathComponent("SyntaxInput.swift")
        try bytes.write(to: input)
        let host = URL(filePath: compiler).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib/swift/host")
        let json = try await process.xcrun(["--sdk", "macosx", "swift", "-I", host.path, "-L", host.path, "-e", parser, input.path, fileName])
        let parsed = try JSONDecoder().decode(ParsedSource.self, from: Data(json.utf8))
        guard parsed.items.allSatisfy({ 0 <= $0.start && $0.start <= $0.end && $0.end <= bytes.count }) else {
            throw NativePipelineRequired(reason: "The Swift parser returned an invalid source range.")
        }
        return parsed
    }

    // The destination runs Swift concurrency even when an override makes the
    // compiler check the selected source against an earlier deployment target.
    private static let concurrencyAvailability = "@available(macOS 10.15, iOS 13.0, watchOS 6.0, tvOS 13.0, *)"

    private struct SourceText {
        let text: Data
        let prefixLength: Int
        let parsed: ParsedSource?
        let importSource: String
        let imports: [SourceItem]
        let importsOffset: Int
        let bodyOffset: Int

        var originalImports: [SourceItem] {
            parsed?.items.filter { $0.start < prefixLength && $0.kind == "import" } ?? []
        }

        // Keep the original diagnostic for the details file. A #sourceLocation
        // directive in the wrapper would change #filePath and import diagnostics.
        func failure(_ diagnostic: String, primary: String, snippet: String, origin: ParsedSource?,
                     modifiers: [(offset: Int, prefix: String)]) -> NativeRuntimeError {
            guard let error = diagnostic.firstMatch(of: /(?:^|\n)([^\n]+):(\d+):(\d+): error: ([^\n]*)/),
                  let line = Int(error.2), var column = Int(error.3) else { return .invocation(diagnostic) }
            func names(_ path: String) -> Bool { error.1 == path || error.1.hasSuffix(": " + path) }
            let first: Int
            if let origin, names(origin.file) {
                first = origin.presumedLine
            } else if names(primary) {
                first = origin?.line ?? (String(decoding: text.prefix(prefixLength), as: UTF8.self).count(where: \.isNewline) + 1)
            } else {
                return .invocation(diagnostic)
            }
            let relative = line - first
            let offset = relative >= bodyOffset ? bodyOffset : importsOffset
            guard relative >= offset, relative - offset <= snippet.count(where: \.isNewline) else { return .invocation(diagnostic) }
            if relative < bodyOffset, !modifiers.isEmpty {
                // Swift's columns and SwiftSyntax's offsets count UTF-8 bytes. Only
                // the import copy has added prefixes, even for a mixed statement line.
                let lines = importSource.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                if lines.indices.contains(relative) {
                    let row = lines[relative]
                    let start = prefixLength + importSource.utf8.distance(from: importSource.startIndex, to: row.startIndex)
                    let range = start..<(start + row.utf8.count)
                    for modifier in modifiers where range.contains(modifier.offset) {
                        let position = modifier.offset - start + 1
                        if column > position { column = max(position, column - modifier.prefix.utf8.count) }
                    }
                }
            }
            return .invocation("codeSnippet:\(relative - offset + 1):\(column): error: \(error.4)\n\n\(diagnostic)")
        }
    }

    @MainActor
    private func sourceText(original: String, fileName: String, entry: String, compiler: [String], directory: URL,
                            process: NativePreviewProcess) async throws -> SourceText {
        var implicitImports: [SourceItem] = []
        var parsed: ParsedSource?
        var imports = ""
        let prelude = compiler.contains("-disable-implicit-concurrency-module-import") ? "import _Concurrency\n" : ""
        var body = prelude + codeSnippet
        let prefix = original + "\n\n"
        if body.contains("import") {
            var statements = Data(prefix.utf8)
            let offset = statements.count
            statements.append(contentsOf: body.utf8)
            let source = try await sourceItems(statements, fileName: fileName, compiler: compiler[0],
                directory: directory, process: process, offset: offset)
            parsed = source
            let items = source.items.filter { $0.start >= offset }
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
        let declaration = """
        \(imports)
        \(Self.concurrencyAvailability)
        @_silgen_name("\(entry)_body")
        @_spi(XcodeMCP) @_Concurrency::MainActor public func \(entry)_body() async throws {

        """
        let start = prelude.count(where: \.isNewline)
        let bodyOffset = start + declaration.count(where: \.isNewline)
        return SourceText(text: Data((prefix + declaration + body + "\n}\n").utf8), prefixLength: prefix.utf8.count,
            parsed: parsed, importSource: imports, imports: implicitImports,
            importsOffset: imports.isEmpty ? bodyOffset : start, bodyOffset: bodyOffset)
    }

    // Compile the launcher in its own module so the selected file can declare names
    // like Task, Swift or Darwin. Both sides of the async call use the same Swift ABI.
    private func driverSource(entry: String, plugin: Bool) -> String {
        // A bundle may hide every symbol from dlsym. A registered class lets the
        // launcher call the driver without changing the bundle's export policy.
        let entryPoint = plugin ? """
        import Foundation

        \(Self.concurrencyAvailability)
        @objc(\(entry)) final class SnippetDriver: NSObject {
            @objc static func startSnippet() { run() }
        }
        """ : """
        \(Self.concurrencyAvailability)
        @c(\(entry)) public func startSnippet() { run() }
        """
        return """
        import CoreFoundation
        import Darwin

        \(entryPoint)

        \(Self.concurrencyAvailability)
        @_silgen_name("\(entry)_body") @MainActor func snippet() async throws

        \(Self.concurrencyAvailability)
        private func run() {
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

    private struct Replacement {
        let object: URL
        let originals: Set<URL>
        let autolinks: URL?
        var files: [URL: URL]
        var archives: [URL: Archive] = [:]
        var partialTraces: [URL: String] = [:]

        init(object: URL, originals: Set<URL>, autolinks: URL?) {
            self.autolinks = autolinks
            self.object = object
            self.originals = originals
            files = Dictionary(uniqueKeysWithValues: originals.map { ($0, object) })
        }

        // Keep -l and -framework references by name: ld deduplicates them
        // with autolink directives, but not with absolute paths under -all_load.
        // A partial link can also look up an individual object with -lName.o.
        @MainActor
        func namedInputSearchFlags(aliases: Set<URL>, products: [URL] = [], paths: [(framework: Bool, url: URL)], flags: [String]) throws -> [String] {
            let root = object.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
            let mode = flags.last { $0 == "-search_dylibs_first" || $0 == "-search_paths_first" }
            let suffixes = NativePreviewBuild.Target.imageSuffixes(in: flags)
            let sparseFrameworks = flags.contains("-search_in_sparse_frameworks")
            var staged: Set<URL> = []
            var options: Set<String> = []
            for product in aliases.union(products).union(archives.keys) {
                let original = product.resolvingSymlinksInPath()
                guard let file = files[original] else { continue }
                let framework = NativePreviewStaging.frameworkBundle(containing: product)
                let name: String
                let alias: URL
                if let framework {
                    name = framework.deletingPathExtension().lastPathComponent
                    alias = root.appendingPathComponent(framework.lastPathComponent).appendingPathComponent(product.lastPathComponent)
                } else {
                    if product.pathExtension == "a", product.lastPathComponent.hasPrefix("lib") {
                        name = String(product.deletingPathExtension().lastPathComponent.dropFirst(3))
                    } else if product.pathExtension == "o" { name = product.lastPathComponent }
                    else { continue }
                    alias = root.appendingPathComponent(product.lastPathComponent)
                }
                // Explicit references were already resolved, including any
                // suffix attached to an individual -framework argument.
                guard aliases.contains(product) || NativePreviewBuild.Target.libraryFile(name: name, framework: framework != nil, in: paths,
                    dylibsFirst: mode == "-search_dylibs_first", imageSuffixes: suffixes, sparseFrameworks: sparseFrameworks)?
                    .resolvingSymlinksInPath() == original,
                      staged.insert(alias).inserted else { continue }
                try FileManager.default.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Link traces use the resolved path to identify loaded archive members.
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
                options.insert(framework == nil ? "-L" : "-F")
            }
            return options.sorted().flatMap { [$0, root.path] }
        }
    }

    // Only temporary objects belong to the snippet. The selected source
    // and Swift sources compiled at link time can both have other outputs.
    private func removeAuxiliaryOutputs(from command: inout [String]) {
        for index in command.indices.reversed() {
            if index > 0, command[index - 1] == "-Xcc" || command[index - 1] == "-Xllvm" { continue }
            if let count = NativePreviewBuildInputs.swiftAuxiliaryOutputOperands(command[index]),
               command.indices.contains(index + count) {
                command.removeSubrange(index...index + count)
            }
        }
    }

    // Relaxing the target's exclusions in the original files can pull in
    // unrelated archives under -all_load. Compile just the snippet imports
    // so Swift emits link directives only for active conditional branches.
    @MainActor
    private func importAutolinks(_ generated: SourceText, command: [String], primary: Int, output: Int,
                                 sources: Set<URL>, paths: NativePreviewBuildInputs.CompilerPaths, directory: URL, workingDirectory: URL?,
                                 process: NativePreviewProcess) async throws -> URL? {
        guard !generated.importSource.isEmpty,
              command.contains(where: { $0 == "-disable-all-autolinking" || $0.hasPrefix("-disable-autolink-") }) else { return nil }
        let file = directory.appendingPathComponent("Imports.swift")
        let object = directory.appendingPathComponent("Imports.o")
        try generated.importSource.write(to: file, atomically: true, encoding: .utf8)
        var invocation = command
        invocation[primary + 1] = file.path
        invocation[output + 1] = object.path
        // Modules can name different libraries in their module maps. Let Swift
        // resolve those names without reimporting the target's bridging header.
        for index in invocation.indices.reversed() {
            if index > 0, invocation[index - 1] == "-Xcc" || invocation[index - 1] == "-Xllvm" { continue }
            switch invocation[index] {
            case "-disable-autolink-frameworks", "-disable-all-autolinking", "-import-underlying-module":
                invocation.remove(at: index)
            case "-disable-autolink-framework", "-disable-autolink-library", "-import-module",
                 "-import-objc-header", "-import-bridging-header", "-internal-import-bridging-header",
                 "-import-pch", "-internal-import-pch", "-bridging-header-pch-key":
                if invocation.indices.contains(index + 1) { invocation.removeSubrange(index...index + 1) }
            default: continue
            }
        }
        if let list = invocation.firstIndex(of: "-filelist"), invocation.indices.contains(list + 1) {
            invocation.removeSubrange(list...list + 1)
        } else {
            let files = Set(sources.map { $0.resolvingSymlinksInPath() })
            invocation.removeAll { argument in
                argument.hasSuffix(".swift") && files.contains(URL(filePath: paths.physical(argument), relativeTo: workingDirectory)
                    .resolvingSymlinksInPath())
            }
        }
        if !invocation.contains("-parse-as-library") { invocation.append("-parse-as-library") }
        // The real compilation has already checked these declarations. The
        // imports alone lack their uses and can trigger UnusedImportAccess.
        invocation.append("-suppress-warnings")
        try await process.runCompiler(invocation, responseFile: directory.appendingPathComponent("Imports.rsp"),
            directory: workingDirectory)
        return object
    }

    @MainActor
    private func compile(source: URL, target: NativePreviewBuild.Target, entry: String, directory: URL,
                         swiftFiles: Set<URL>, rebuild: Bool,
                         session: NativePreviewSession, paths: NativePreviewBuildInputs.CompilerPaths, process: NativePreviewProcess) async throws -> Replacement {
        var command = target.compilerCommand.arguments
        let workingDirectory = target.compilerCommand.workingDirectory
        func fileList(_ operand: String) throws -> [String] {
            let physical = paths.physical(operand)
            let url = URL(filePath: physical, relativeTo: workingDirectory)
            return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        }
        var configuration = target.compilerCommand.importerConfiguration
        try NativePreviewBuildInputs.removeImporterOutputs(from: &command, directory: workingDirectory, architecture: target.architecture,
                                                          tracking: &configuration, allowingImplicitModules: true)
        removeAuxiliaryOutputs(from: &command)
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
            } else if option == "-disable-implicit-swift-modules" {
                // A snippet can import modules outside the original build graph.
                command.remove(at: index)
            }
        }
        guard !command.contains("-primary-filelist"),
              let primary = command.firstIndex(of: "-primary-file"), primary == command.lastIndex(of: "-primary-file"),
              command.indices.contains(primary + 1),
              URL(filePath: paths.physical(command[primary + 1]), relativeTo: workingDirectory)
                .resolvingSymlinksInPath() == source.resolvingSymlinksInPath(),
              let output = command.firstIndex(of: "-o"), output == command.lastIndex(of: "-o"), command.indices.contains(output + 1) else {
            throw NativePipelineRequired(reason: "Xcode did not provide a per-file Swift compilation command for \(source.lastPathComponent).")
        }

        let replacement = directory.appendingPathComponent("Snippet.swift")
        let mapping = directory.appendingPathComponent("Snippet.json")
        let primaryPath = command[primary + 1]
        // Script globals use a different access convention when compiled as a library.
        // Every Swift caller must see it, including indirect callers in other source files.
        let library = command.contains("-parse-as-library")
        let script = library ? nil : swiftFiles.first { $0.lastPathComponent == "main.swift" }
        let wholeModule = script != nil || rebuild
        let inputs: Set<URL>
        if wholeModule { inputs = swiftFiles }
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
        let generated = try await sourceText(original: original, fileName: URL(filePath: primaryPath).lastPathComponent,
            entry: entry, compiler: command, directory: directory, process: process)
        let start = Date()
        var moduleInputs = try session.prepareSnippetModules()
        moduleInputs.formUnion(configuration.files)
        command += NativePreviewStaging.swiftModuleCaches(in: session.snippetModulesDirectory)
        let importCommand = command
        // Keep Xcode's overlays for the SDK and other inputs.
        // The import and script retries match source diagnostics as plain text.
        command += ["-vfsoverlay", mapping.path, "-no-color-diagnostics"]
        let sources: [String]
        if !wholeModule && paths.prefixes.isEmpty {
            sources = []
        } else if let list = command.firstIndex(of: "-filelist"), command.indices.contains(list + 1) {
            // The list already includes the primary file. Swift rejects a
            // positional source alongside it when compiling the whole module.
            sources = try fileList(command[list + 1])
            if wholeModule { command.removeSubrange(primary...primary + 1) }
        } else {
            if wholeModule { command.remove(at: primary) }
            sources = command
        }
        // A per-file compile still reads other files for their declarations.
        // The cache replay maps alone do not make their virtual paths readable.
        var otherInputs: [[String: String]] = []
        for input in sources where input != primaryPath && input.hasSuffix(".swift") {
            let physical = paths.physical(input)
            if physical != input {
                otherInputs.append(["type": "file", "name": input, "external-contents": physical])
            }
        }
        func writeOverlay(_ roots: [[String: String]], to url: URL) throws {
            try JSONSerialization.data(withJSONObject: ["version": 0, "use-external-names": false, "roots": roots]).write(to: url)
        }
        if !otherInputs.isEmpty {
            // Later overlays have priority. Keep Xcode's source redirects
            // above these fallback paths and the snippet replacement last.
            let fallback = directory.appendingPathComponent("Sources.json")
            try writeOverlay(otherInputs, to: fallback)
            command.insert(contentsOf: ["-vfsoverlay", fallback.path], at: command.dropFirst().first == "-frontend" ? 2 : 1)
        }
        let main: String?
        if wholeModule {
            main = library ? nil : sources.first { $0.hasSuffix("/main.swift") || $0 == "main.swift" }
        } else {
            // A single-file executable can use script globals in a file with any name.
            main = !library && swiftFiles.count == 1 ? primaryPath : nil
        }
        if !library { command.append("-parse-as-library") }
        let dependencies = directory.appendingPathComponent("Snippet.d")
        command += ["-emit-dependencies-path", dependencies.path, "-track-system-dependencies"]
        var explicitImports: [String: String] = [:]
        var scriptInput: URL?
        var roots = [[String: String]]()
        while true {
            let modifiers = generated.imports.compactMap { item -> (offset: Int, prefix: String)? in
                guard let module = item.module, let access = explicitImports[module],
                      let keyword = item.keyword, (item.start..<item.end).contains(keyword) else { return nil }
                return (keyword, access + " ")
            }
            if scriptInput == nil {
                var text = generated.text
                for modifier in modifiers.reversed() {
                    text.insert(contentsOf: modifier.prefix.utf8, at: modifier.offset)
                }
                try text.write(to: replacement)
                roots = [["type": "file", "name": primaryPath, "external-contents": replacement.path]]
                scriptInput = main == primaryPath ? replacement : script
            }
            try writeOverlay(roots, to: mapping)
            do {
                try await process.runCompiler(command, responseFile: directory.appendingPathComponent("Snippet.rsp"),
                    directory: workingDirectory)
                if let data = try? Data(contentsOf: dependencies),
                   let files = try? NativePreviewBuildInputs.makefileInputs(data, relativeTo: workingDirectory) {
                    let developer = process.developerDirectory.path + "/"
                    for file in files {
                        let name = paths.physical(file.path)
                        if !name.hasPrefix(developer) { moduleInputs.insert(URL(filePath: name)) }
                    }
                    try await session.retainSnippetModules(inputs: moduleInputs, compiledAfter: start)
                }
                break
            } catch NativeRuntimeError.invocation(let diagnostic) {
                if !generated.imports.isEmpty {
                    let levels = importModifiers(diagnostic, imports: generated.imports, original: generated.originalImports)
                    if levels.keys.contains(where: { explicitImports[$0] == nil }) {
                        explicitImports.merge(levels) { current, _ in current }
                        scriptInput = nil
                        continue
                    }
                }
                guard let input = scriptInput, let main, let copy = try await isolatedScript(diagnostic,
                    compiler: command[0], input: input, fileName: URL(filePath: main).lastPathComponent,
                    directory: directory, process: process) else {
                    // An open #sourceLocation in the saved file also covers the appended code.
                    var origin = generated.parsed
                    if origin == nil, original.contains("#sourceLocation") {
                        origin = try? await sourceItems(generated.text, fileName: primaryPath, compiler: command[0],
                            directory: directory, process: process, offset: generated.prefixLength)
                    }
                    try Task.checkCancellation()
                    throw generated.failure(diagnostic, primary: primaryPath, snippet: codeSnippet, origin: origin, modifiers: modifiers)
                }
                scriptInput = copy
                roots.removeAll { $0["name"] == main }
                roots.append(["type": "file", "name": main, "external-contents": copy.path])
            }
        }
        let autolinks = try await importAutolinks(generated, command: importCommand, primary: primary, output: output,
            sources: swiftFiles, paths: paths, directory: directory, workingDirectory: workingDirectory, process: process)
        return Replacement(object: object, originals: Set(originals.map { $0.file.resolvingSymlinksInPath() }), autolinks: autolinks)
    }

    // Only the compiler sees which imports are active across source files. In the
    // same file, Swift diagnoses the weaker declaration, which can be either one
    // when the target enables InternalImportsByDefault.
    private func importModifiers(_ diagnostic: String, imports: [SourceItem], original: [SourceItem]) -> [String: String] {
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
        let conflict = /(?:^|\n)([^\n]+):(\d+):(\d+): (?:error|warning): module '([^']+)' is imported as '([a-z]+)' from the same file; this '([a-z]+)' access level/
        for match in diagnostic.matches(of: conflict) {
            let module = String(match.4)
            guard modules.contains(module) else { continue }
            // Splitting the snippet moves its #sourceLocation directives into
            // the body. Only the saved file's declarations keep their positions.
            let inSource = original.contains { $0.module == module && $0.contains(match.1, line: match.2, column: match.3) }
            levels[module] = String(inSource ? match.6 : match.5)
        }
        return levels
    }

    // Only script globals have implicit main-actor isolation. Applying -default-isolation
    // to the entire module would also change unrelated, nonisolated helper functions.
    @MainActor
    private func isolatedScript(_ diagnostic: String, compiler: String, input: URL, fileName: String,
                                directory: URL, process: NativePreviewProcess) async throws -> URL? {
        let errors = diagnostic.matches(of: /(?:^|\n)([^\n]+):(\d+):(\d+): error: (.*)/)
        guard !errors.isEmpty else { return nil }
        var bytes = try Data(contentsOf: input)
        let items = try await sourceItems(bytes, fileName: fileName, compiler: compiler, directory: directory, process: process).items
        // A hashbang is valid only in script mode. Keep source offsets intact.
        let hasHashbang = bytes.starts(with: "#!".utf8)
        if hasHashbang { bytes.replaceSubrange(0..<2, with: "//".utf8) }
        // Isolating a binding can expose another initializer that reads it.
        let annotation = "@_Concurrency::MainActor ".utf8
        let bindings = items.filter { $0.kind == "binding" }
        let globals = bindings.filter { item in
            !bytes[item.start...].starts(with: annotation)
                && errors.contains { item.contains($0.1, line: $0.2, column: $0.3) }
        }
        // The selected file's imports do not make the annotation visible in
        // main.swift. An existing import there can have its own access level.
        let declaration = "\nimport _Concurrency\n".utf8
        let needsImport = errors.contains { error in
            (error.4.hasPrefix("unknown attribute '_Concurrency::MainActor'")
                || error.4.hasPrefix("'MainActor' is not imported through module '_Concurrency'"))
                && bindings.contains { $0.contains(error.1, line: error.2, column: error.3) }
        } && !bytes.suffix(declaration.count).elementsEqual(declaration)
        guard hasHashbang || !globals.isEmpty || needsImport else { return nil }
        for item in globals.reversed() { bytes.insert(contentsOf: annotation, at: item.start) }
        if needsImport { bytes.append(contentsOf: declaration) }
        let copy = directory.appendingPathComponent("Script.swift")
        try bytes.write(to: copy)
        return copy
    }

    @MainActor
    private func stageResources(source: NativePreviewBuild.Target, hostOutput: URL?,
                                platform: NativePreviewPlatform, directory: URL) throws -> URL {
        let files = FileManager.default
        for bundle in source.resourceURLs {
            try files.copyItem(at: bundle, to: directory.appendingPathComponent(bundle.lastPathComponent))
        }
        guard let output = hostOutput,
              let product = NativePreviewStaging.productBundle(containing: output) ?? NativePreviewStaging.frameworkBundle(containing: output),
              let bundle = Bundle(url: product), let resources = bundle.resourceURL?.resolvingSymlinksInPath() else {
            return directory.appendingPathComponent("Snippet")
        }
        let name = product.deletingPathExtension().lastPathComponent
        let staged = directory.appendingPathComponent(name + ".app", isDirectory: true)
        if product.pathExtension != "framework" {
            return try stageBundle(bundle, at: staged, platform: platform)
        }
        let executableDirectory = platform.executableDirectory(in: staged)
        try files.createDirectory(at: executableDirectory, withIntermediateDirectories: true)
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

    // Bundle(for:) identifies the bundle containing the class's loaded image.
    // Preserve a plug-in separately from the loader that supplies Bundle.main.
    @MainActor
    private func stagePlugin(for host: NativePreviewBuild.Target, platform: NativePreviewPlatform, directory: URL) throws -> URL? {
        guard let output = host.outputURL else { return nil }
        let parent = output.deletingLastPathComponent()
        let product = platform.isSimulator ? parent : parent.deletingLastPathComponent().deletingLastPathComponent()
        guard let bundle = Bundle(url: product),
              bundle.executableURL?.resolvingSymlinksInPath() == output.resolvingSymlinksInPath(),
              try NativePreviewBinary.file(at: output, architecture: host.architecture)?.header.fileType == .bundle else { return nil }
        let staged = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(product.lastPathComponent, isDirectory: true)
        return try stageBundle(bundle, at: staged, platform: platform)
    }

    private func stageBundle(_ bundle: Bundle, at staged: URL, platform: NativePreviewPlatform) throws -> URL {
        let files = FileManager.default
        let product = bundle.bundleURL
        let name = product.deletingPathExtension().lastPathComponent
        let executableDirectory = platform.executableDirectory(in: staged)
        try files.createDirectory(at: executableDirectory, withIntermediateDirectories: true)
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

    @MainActor
    private func buildPluginLauncher(entry: String, plugin: URL, executable: URL, directory: URL,
                                     target: String, sdk: String, sdkRoot: String, linkerArguments: [String],
                                     process: NativePreviewProcess) async throws {
        let launcher = directory.appendingPathComponent("Launcher.m")
        // Treat the path as bytes, including quotes and backslashes in product names.
        let bytes = plugin.path.utf8.map { String(Int8(bitPattern: $0)) }.joined(separator: ",")
        try """
        #include <dlfcn.h>
        #include <objc/runtime.h>
        #include <stdio.h>
        @protocol SnippetDriver
        + (void)startSnippet;
        @end
        int main(void) {
            static const char path[] = { \(bytes), 0 };
            if (!dlopen(path, RTLD_NOW)) {
                const char *error = dlerror();
                if (error) fputs(error, stderr);
                return 1;
            }
            Class<SnippetDriver> driver = objc_lookUpClass("\(entry)");
            if (!driver) {
                fputs("The bundle did not register its snippet driver.", stderr);
                return 1;
            }
            [driver startSnippet];
            return 0;
        }
        """.write(to: launcher, atomically: true, encoding: .utf8)
        _ = try await process.xcrun(["--sdk", sdk, "clang", "-target", target, "-isysroot", sdkRoot,
                                     launcher.path, "-lobjc", "-o", executable.path] + linkerArguments.flatMap { ["-Xlinker", $0] })
    }

    // A relocatable link resolves symbols and can incorporate force-loaded
    // members before the consuming app sees any of its own archives.
    @MainActor
    private func partialLink(_ target: NativePreviewBuild.Target, replacing replacement: Replacement? = nil, requiredSymbol: String? = nil,
                             directory: URL, sdk: String, process: NativePreviewProcess) async throws -> (object: URL, trace: String) {
        let inputs = try target.linkedInputs()
        let file = try NativePreviewStaging.stagedOutput(for: target, inputs: inputs, in: directory,
            fallback: directory.appendingPathComponent("Partial.o"))
        // Once the linker has folded an archive member into Partial.o, the
        // final link no longer reports the archive that supplied that code.
        let trace = directory.appendingPathComponent("Partial.log")
        try await NativePreviewStaging.withLinkFiles(in: directory) { auxiliary in
            var inserted = false
            var flags = ["-why_load"]
            if let requiredSymbol { flags += ["-u", requiredSymbol] }
            var command = try NativePreviewStaging.stagedLinkCommand(target, arguments: inputs.driverArguments,
                output: file, directory: auxiliary, linkerArguments: flags) { path in
                guard let replacement, let original = target.url(for: path)?.resolvingSymlinksInPath(),
                      let staged = replacement.files[original] else { return path }
                if replacement.originals.contains(original) {
                    guard !inserted else { return nil }
                    inserted = true
                }
                return staged.path
            }
            if let replacement {
                let flags = inputs.arguments.map(\.value)
                let paths = target.searchPaths(in: flags).map { (framework: $0.argument != "-L", url: $0.url) }
                let names = inputs.items.compactMap { item -> URL? in
                    guard case .library(let library) = item else { return nil }
                    return library.file
                }
                let aliases = try replacement.namedInputSearchFlags(aliases: Set(names), paths: paths, flags: flags)
                command.insert(contentsOf: aliases, at: 1)
                if !inserted && !inputs.files.contains(where: { replacement.files[$0.resolvingSymlinksInPath()] != nil }) {
                    throw NativePipelineRequired(reason: "Xcode did not identify the snippet's input to \(target.buildableName).")
                }
            }
            try await process.runCompiler(command, responseFile: auxiliary.appendingPathComponent("Partial.rsp"), sdk: sdk,
                directory: target.driverDirectory, errorLog: trace)
        }
        return (file, String(decoding: try Data(contentsOf: trace), as: UTF8.self))
    }

    private struct ArchiveLoad: Hashable {
        let file: URL
        let index: Int

        init?(_ line: Substring, architecture: String) {
            guard let load = line.range(of: " caused load of ") else { return nil }
            let member = line[load.upperBound...]
            guard let match = member.firstMatch(of: #/\[([0-9]+)\]\(/#), let index = Int(match.1) else { return nil }
            var path = member[..<match.range.lowerBound]
            let slice = "[\(architecture)]"
            if path.hasSuffix(slice) { path.removeLast(slice.count) }
            file = URL(filePath: String(path)).resolvingSymlinksInPath()
            self.index = index
        }
    }

    // A partial link can leave the snippet in an archive. Ask ld which extra
    // members the entry needs. Linking the entire archive under the host's
    // -all_load would run unrelated initializers and duplicate prior loads.
    @MainActor
    private func deferredMembers(in selection: NativePreviewStaging.Selection, replacement: Replacement, entry: String,
                                 directory: URL, sdk: String, process: NativePreviewProcess) async throws -> (files: [URL], trace: String) {
        guard !replacement.archives.isEmpty, !replacement.partialTraces.isEmpty else { return ([], "") }
        let symbol = "_\(entry)_body"
        var providers = replacement.originals
        var consumer: NativePreviewBuild.Target?
        for target in [selection.source] + selection.intermediates {
            guard let product = target.outputURL?.resolvingSymlinksInPath() else { continue }
            if let archive = replacement.archives[product] {
                if !providers.isDisjoint(with: archive.members) { providers.insert(product) }
            } else if let file = replacement.files[product], replacement.partialTraces[product] != nil {
                if try NativePreviewBinary.file(at: file, architecture: target.architecture)?.symbol(named: symbol) != nil {
                    providers.insert(product)
                } else if try target.linkedInputs().files.contains(where: { providers.contains($0.resolvingSymlinksInPath()) }) {
                    consumer = target
                }
            }
        }
        guard let consumer,
              try !selection.host.linkedInputs().files.contains(where: { providers.contains($0.resolvingSymlinksInPath()) }) else {
            return ([], "")
        }
        let stage = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let partial = try await partialLink(consumer, replacing: replacement, requiredSymbol: symbol, directory: stage,
            sdk: sdk, process: process)
        func loads(_ trace: String) -> [ArchiveLoad] {
            trace.split(whereSeparator: \.isNewline).compactMap { ArchiveLoad($0, architecture: consumer.architecture) }
        }
        let original = Set(replacement.partialTraces.values.flatMap(loads))
        let added = loads(partial.trace).filter { !original.contains($0) }
        return (try extract(added, architecture: consumer.architecture, in: stage), partial.trace)
    }

    @MainActor
    private func extract(_ loads: [ArchiveLoad], architecture: String, in stage: URL) throws -> [URL] {
        var objects: [URL] = []
        var groups = Dictionary(grouping: loads, by: \.file)
        for load in loads {
            guard let group = groups.removeValue(forKey: load.file) else { continue }
            let indices = Set(group.map(\.index))
            let members = try NativePreviewBinary.archiveObjects(in: load.file, architecture: architecture) { index, _ in
                indices.contains(index)
            }
            for member in members {
                let object = stage.appendingPathComponent("Deferred-\(objects.count).o")
                try member.data.write(to: object)
                objects.append(object)
            }
        }
        return objects
    }

    private struct Archive {
        let original: URL
        let file: URL?
        let linkedByHost: Bool
        let members: [URL]
        let restored: [URL: URL]
    }

    // Keep unreferenced members lazy unless the host explicitly loads them.
    @MainActor
    private func makeArchive(for target: NativePreviewBuild.Target, output: URL, selection: NativePreviewStaging.Selection,
                             replacement: Replacement, directory: URL, sdk: String, process: NativePreviewProcess) async throws -> Archive {
        let file = directory.appendingPathComponent("Archive.a")
        let members = try NativePreviewStaging.mergedInputs(of: target, includeArchives: true)
        // Build phases may have removed the original objects after libtool
        // ran. Recover only the missing files from the selected architecture.
        let missing = members.filter {
            replacement.files[$0] == nil && !FileManager.default.fileExists(atPath: $0.path)
        }
        let names = Set(missing.map(\.lastPathComponent))
        var restored: [URL: URL] = [:]
        if !missing.isEmpty {
            let objects = try NativePreviewBinary.archiveObjects(in: output, architecture: target.architecture) { _, name in
                names.contains(name)
            }
            let available = Dictionary(grouping: objects, by: \.name)
            for member in missing {
                guard let matches = available[member.lastPathComponent], matches.count == 1, let object = matches.first else {
                    throw NativePipelineRequired(reason: "Could not identify \(member.lastPathComponent) in \(target.buildableName) after the build removed its object files.")
                }
                let copy = directory.appendingPathComponent("Member-\(object.index).o")
                try object.data.write(to: copy)
                restored[member] = copy
            }
        }
        // A consumer may link some or all objects directly. Including them
        // in the archive again would define their symbols twice with -all_load.
        var direct: Set<URL> = []
        var linkedByHost = false
        var linksArchive = true
        if selection.host.outputURL != output {
            let inputs = try selection.host.linkDependencies(includingAutolinks: true)
            let hostFiles = Set(inputs.files.map { $0.resolvingSymlinksInPath() })
            let shared = hostFiles.intersection(members)
            let objects = try shared.filter { member in
                if replacement.originals.contains(member) || restored[member] != nil { return true }
                return try !NativePreviewBinary.isStaticArchive(at: member, architecture: target.architecture)
            }
            linkedByHost = hostFiles.contains(output.resolvingSymlinksInPath())
            linksArchive = objects.isEmpty || linkedByHost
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
            } else if let nested = replacement.archives[member] {
                if let file = nested.file { inputs.append(file.path) }
            } else {
                inputs.append((replacement.files[member] ?? restored[member] ?? member).path)
            }
        }
        if !inserted && output == selection.source.outputURL { inputs.append(replacement.object.path) }
        // The consumer may have linked every object directly. In that case
        // it still needs the recovered files, but no archive to load.
        let archive = Archive(original: output.resolvingSymlinksInPath(), file: inputs.isEmpty ? nil : file,
            linkedByHost: linkedByHost, members: members, restored: restored)
        guard !inputs.isEmpty else { return archive }
        var command = ["libtool", "-static", "-arch_only", target.architecture]
        // Preserve common-symbol indexing and libtool's autolink member.
        // A consumer of individual objects supplies its own dependencies.
        let flags = linksArchive ? target.linkCommandLine : []
        for (index, flag) in flags.enumerated() {
            if flag == "-c" || flag.hasPrefix("-ref-l") || flag == "-encode_sdk_libraries_as_references" {
                command.append(flag)
            } else if flag == "-ref-framework" || flag == "-syslibroot", flags.indices.contains(index + 1) {
                command += [flag, flags[index + 1]]
            }
        }
        command += inputs + ["-o", file.path]
        try await process.runCompiler(command, responseFile: directory.appendingPathComponent("Archive.rsp"), sdk: sdk,
            directory: target.linkerDirectory)
        return archive
    }

    // ld can load an archive through an autolink directive in the replacement
    // object. Only the linker knows which of these references it followed.
    @MainActor
    private func linkedSettings(for files: [URL], in selection: NativePreviewStaging.Selection, replacement: Replacement, diagnostic: String,
                                partialTrace: @MainActor (NativePreviewBuild.Target, URL) async throws -> String,
                                traceFailed: (URL, any Error) throws -> Void) async throws
        -> (targets: [NativePreviewBuild.Target], paths: [(argument: String, url: URL)]) {
        let source = selection.source
        let candidates = source.dependencies + selection.dependencyTargets + selection.intermediates
        var products: [URL: Int] = [:]
        var providers: [URL: [Int]] = [:]
        var seen = Set([selection.host, source].compactMap { $0.outputURL?.resolvingSymlinksInPath() })
        for (index, target) in candidates.enumerated() {
            guard target.architecture == source.architecture, target.sdkRoot == source.sdkRoot, target.sdkVariant == source.sdkVariant,
                  let output = target.outputURL?.resolvingSymlinksInPath(), seen.insert(output).inserted else { continue }
            products[output] = index
            for file in target.objectFiles { providers[file.resolvingSymlinksInPath(), default: []].append(index) }
        }
        // A product can also appear as an input in other targets' object lists.
        for (file, index) in products { providers[file] = [index] }
        var targets: [NativePreviewBuild.Target] = []
        var paths: [(argument: String, url: URL)] = []
        var collected: Set<Int> = []
        var expanded: [URL: Set<Int>] = [:]
        var loaded: [URL: Set<Int>] = [:]
        var missing: [(framework: Bool, name: String)] = []
        var originalArchives: [URL: URL] = [:]
        for archive in replacement.archives.values {
            if let file = archive.file { originalArchives[file.resolvingSymlinksInPath()] = archive.original }
        }
        // -why_load spells paths physically (e.g. /private/var instead
        // of /var). Resolve both sides before looking up the product.
        func recordLoads(_ log: String) -> [URL] {
            var archives: [URL] = []
            var queued: Set<URL> = []
            for line in log.split(whereSeparator: \.isNewline) {
                if let match = line.firstMatch(of: #/auto-linked (library|framework) '(.+)': .+ not found/#) {
                    missing.append((match.1 == "framework", String(match.2)))
                }
                guard let member = ArchiveLoad(line, architecture: source.architecture) else { continue }
                let file = originalArchives[member.file] ?? member.file
                if loaded[file, default: []].insert(member.index).inserted, queued.insert(file).inserted {
                    archives.append(file)
                }
            }
            return archives
        }
        var pending = files + recordLoads(diagnostic)
        func activeInputs(of file: URL, inputs: [URL]) throws -> [URL] {
            guard let members = loaded[file] else { return inputs }
            let built = inputs.map { $0.resolvingSymlinksInPath() }.filter { products[$0] != nil || replacement.archives[$0] != nil }
            let merged = try NativePreviewBinary.mergedMembers(in: replacement.files[file] ?? file, loaded: members,
                inputs: built.map { replacement.files[$0] ?? $0 }, architecture: source.architecture)
            return built.filter { input in
                let staged = replacement.files[input] ?? input
                if let indices = merged.archives[staged] {
                    loaded[input, default: []].formUnion(indices)
                    return true
                }
                return merged.objects.contains(staged)
            }
        }
        // libtool flattens its inputs. Follow the loaded members back through
        // each containing archive before looking up their original settings.
        for target in selection.intermediates.reversed() + [source] {
            guard let file = target.outputURL?.resolvingSymlinksInPath(),
                  let archive = replacement.archives[file], loaded[file] != nil else { continue }
            do { pending += try activeInputs(of: file, inputs: archive.members) }
            catch { try traceFailed(file, error) }
        }
        func collectSettings(for file: URL, provider index: Int) async throws {
            let isProduct = products[file] == index
            // A later partial link can reveal more members of a product
            // whose own settings were already collected.
            if isProduct ? expanded[file] == (loaded[file] ?? []) : collected.contains(index) { return }
            let target = candidates[index]
            guard let output = target.outputURL,
                  try NativePreviewBinary.isStaticLibrary(at: output, architecture: target.architecture) else { return }
            if isProduct, loaded[file] == nil,
               try NativePreviewBinary.isStaticArchive(at: file, architecture: target.architecture) { return }
            let inputs = try target.linkedInputs()
            guard isProduct || inputs.files.contains(where: { $0.resolvingSymlinksInPath() == file }) else { return }
            // The host can link an individual object before it pulls a
            // different member from that object's archive.
            if isProduct {
                expanded[file] = loaded[file] ?? []
                var traced: [URL] = []
                if inputs.arguments.contains(where: { $0.value == "-r" }) {
                    // Explicitly loaded archives need no replay, even when
                    // Xcode has already discarded the other intermediates.
                    let all = inputs.arguments.last { $0.value == "-all_load" || $0.value == "-noall_load" }?.value == "-all_load"
                    var needsTrace = false
                    for item in inputs.items {
                        guard let input = item.file?.resolvingSymlinksInPath(), products[input] != nil,
                              try NativePreviewBinary.isStaticArchive(at: input, architecture: source.architecture) else { continue }
                        let forced = switch item {
                        case .file(_, let option, _): option == "-force_load"
                        case .library(let library): library.option == "-force-l"
                        }
                        if all || forced {
                            loaded[input] = try NativePreviewBinary.archiveMemberIndices(at: input, architecture: source.architecture)
                        } else {
                            needsTrace = true
                        }
                    }
                    if needsTrace { traced = recordLoads(try await partialTrace(target, file)) }
                }
                // A trace identifies the active members. Explicit inputs keep
                // their own search order ahead of any autolinked archives.
                pending += try activeInputs(of: file, inputs: inputs.files)
                pending += traced
            }
            guard collected.insert(index).inserted else { return }
            targets.append(target)
            paths += target.searchPaths(in: inputs.arguments.map(\.value))
            if let resolve = selection.archiveSearchPaths {
                paths += try await resolve(target)
            } else {
                paths += try target.compilerSearchPaths
            }
        }
        var cursor = 0
        while cursor < pending.count {
            let file = pending[cursor].resolvingSymlinksInPath()
            cursor += 1
            for index in providers[file, default: []] {
                do { try await collectSettings(for: file, provider: index) }
                catch { try traceFailed(file, error) }
            }
        }
        // The first link cannot report a loaded member if the named library
        // itself was missing. Only expose its directory for a unique match.
        for reference in missing {
            let directories = Set(products.keys.compactMap { output -> URL? in
                if reference.framework {
                    guard let framework = NativePreviewStaging.frameworkBundle(containing: output),
                          framework.lastPathComponent == reference.name + ".framework" else { return nil }
                    return framework.deletingLastPathComponent()
                }
                guard ["lib\(reference.name).a", "lib\(reference.name).dylib"].contains(output.lastPathComponent) else { return nil }
                return output.deletingLastPathComponent()
            })
            if directories.count == 1, let directory = directories.first {
                paths.append((reference.framework ? "-F" : "-L", directory))
            }
        }
        return (targets, paths)
    }

    // Compile link-time sources with the same language, SDK and flags
    // selected by the original driver. Only ld consumes the replacement objects.
    @MainActor
    private func compileLinkSources(of owner: NativePreviewBuild.Target, inputs: NativePreviewBuild.Target.LinkInputs,
                                    substituting objectsByPath: [URL: URL], in directory: URL, sdk: String,
                                    process: NativePreviewProcess) async throws -> [URL: URL] {
        guard let driver = owner.linkCommandLine.first else { return [:] }
        let swift = NativePreviewBuildInputs.ResponseFileSyntax.driver(owner.linkCommandLine) == .swiftDriver
        let clangDrivers: Set<String> = ["clang", "clang++", "cc", "c++"]
        guard swift || clangDrivers.contains(URL(filePath: driver).lastPathComponent) else { return [:] }
        let sources = inputs.driverArguments.filter(\.isSwiftSource).map(\.value)
        let files = Set(inputs.files)
        let explicitLanguage = inputs.driverArguments.contains {
            ($0.destination == .compiler || $0.destination == .clangCompiler) && $0.value == "-x"
        }
        let needsClang = inputs.driverArguments.contains { argument in
            guard argument.destination == .driver || argument.destination == .clang, !argument.value.hasPrefix("-"),
                  let url = owner.url(for: argument.value), files.contains(url) else { return false }
            return explicitLanguage || !["o", "a", "dylib", "tbd", "bc", "swiftmodule", "swift"].contains(url.pathExtension)
        }
        guard needsClang || !sources.isEmpty else { return [:] }
        let scratch = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        // Even a dry run can remove diagnostics and checks whether the
        // original object (which the snippet replaces) is still on disk.
        let product = try NativePreviewStaging.stagedOutput(for: owner, inputs: inputs, in: scratch,
            fallback: scratch.appendingPathComponent("Product"))
        var staged = try NativePreviewStaging.stagedLinkCommand(owner, arguments: inputs.driverArguments,
            output: product, directory: scratch) { path in
            guard let url = owner.url(for: path) else { return path }
            return objectsByPath[url.resolvingSymlinksInPath()]?.path ?? path
        }
        let unavailable = NativePipelineRequired(reason: "Xcode did not identify the objects compiled while linking \(owner.buildableName).")
        var objects: [URL: URL] = [:]
        // Give both drivers the same object paths. Swift can produce one file
        // for the whole module (the empty key), or one per source, including
        // bitcode when link-time optimization is enabled.
        let map = scratch.appendingPathComponent("LinkObjects.json")
        let outputFlags = ["-output-file-map", map.path]
        var outputs: [String: URL] = [:]
        if !sources.isEmpty {
            for (index, source) in (sources + [""]).enumerated() {
                outputs[source] = scratch.appendingPathComponent("Link-\(index).o")
            }
            let mapping = outputs.mapValues { ["object": $0.path, "llvm-bc": $0.path] }
            try JSONEncoder().encode(mapping).write(to: map)
            staged.insert(contentsOf: outputFlags, at: staged.firstIndex(of: "--") ?? staged.endIndex)
        }
        let jobs = try await process.compilerJobs(staged, sdk: sdk, directory: owner.driverDirectory, scratch: scratch)
        if !sources.isEmpty {
            // Let the driver schedule the prerequisites of an explicit module
            // build. Its printed jobs need not be in dependency order.
            func moduleName() throws -> String {
                for job in jobs where job.dropFirst().first == "-frontend" {
                    let command = try owner.expandedCommand(job, in: owner.driverDirectory)
                    guard command.dropFirst(2).first == "-c" || command.dropFirst(2).first == "-emit-bc",
                          let name = command.lastIndex(of: "-module-name"), command.indices.contains(name + 1) else { continue }
                    return command[name + 1]
                }
                throw unavailable
            }
            var compiler = try [driver] + inputs.swiftCompilerArguments + ["-c", "-module-name", moduleName()]
            compiler += NativePreviewStaging.swiftModuleCaches(in: scratch) + outputFlags + ["--"] + sources
            try await process.runCompiler(compiler, responseFile: scratch.appendingPathComponent("Swift.rsp"),
                sdk: driver.hasPrefix("/") ? nil : sdk, directory: owner.driverDirectory)
            let wholeModule = outputs[""].flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            for source in sources {
                guard let url = owner.url(for: source, swiftSource: true),
                      let file = wholeModule ?? outputs[source], FileManager.default.fileExists(atPath: file.path) else { throw unavailable }
                objects[url.resolvingSymlinksInPath()] = file
            }
        }
        guard needsClang else { return objects }
        let clangJobs: [[String]]
        if swift {
            // The Swift driver can pass additional sources to Clang.
            guard let link = jobs.first(where: { job in
                job.first.map { clangDrivers.contains(URL(filePath: $0).lastPathComponent) } == true
            }) else { throw unavailable }
            clangJobs = try await process.compilerJobs(link, sdk: sdk, directory: owner.driverDirectory, scratch: scratch)
        } else {
            clangJobs = jobs
        }
        // An assembly source can pass through the preprocessor before the
        // assembler. Keep the original source associated with its final object.
        var intermediates: [String: (source: URL, file: URL)] = [:]
        for (index, job) in clangJobs.enumerated() {
            guard let tool = job.first, let mode = job.dropFirst().first,
                  mode == "-cc1" || mode == "-cc1as" || URL(filePath: tool).lastPathComponent == "as",
                  let path = job.last, let input = owner.url(for: path),
                  let output = job.lastIndex(of: "-o"), job.indices.contains(output + 1) else { continue }
            var compiler = job
            let original = job[output + 1]
            let file = scratch.appendingPathComponent("Clang-\(index)").appendingPathExtension(URL(filePath: original).pathExtension)
            compiler[output + 1] = file.path
            let source = intermediates[path]?.source ?? input.resolvingSymlinksInPath()
            if let previous = intermediates[path] { compiler[job.count - 1] = previous.file.path }
            for i in compiler.indices.reversed() {
                // Unlike the driver, cc1 disables implicit modules without a cache path.
                if compiler[i].hasPrefix("-fmodules-cache-path=") {
                    compiler[i] = "-fmodules-cache-path=" + scratch.appendingPathComponent("ModuleCache").path
                } else if let count = NativePreviewBuildInputs.clangAuxiliaryOutputOperands(compiler[i]), compiler.indices.contains(i + count) {
                    compiler.removeSubrange(i...i + count)
                }
            }
            try await process.runCompiler(compiler, responseFile: scratch.appendingPathComponent("Clang-\(index).rsp"),
                directory: owner.linkerDirectory)
            intermediates[original] = (source, file)
            objects[source] = file
        }
        return objects
    }

    // An executable cannot link against another executable. Keep the loader's
    // definitions in a separate image so the bundle can define the same symbols.
    @MainActor
    private func bundleLoader(_ file: URL?, selection: NativePreviewStaging.Selection,
                              directory: URL, sdk: String, process: NativePreviewProcess) async throws -> URL? {
        let host = selection.host
        guard let file else { return nil }
        let targets = selection.dependencyTargets.filter {
            $0.architecture == host.architecture && $0.sdkRoot == host.sdkRoot && $0.sdkVariant == host.sdkVariant
        }
        let target = targets.first { $0.outputURL?.resolvingSymlinksInPath() == file }
        if FileManager.default.fileExists(atPath: file.path),
           try NativePreviewBinary.isDynamicLibrary(at: file, architecture: host.architecture) {
            return file
        }
        guard let target else {
            // A Debug loader can be a launcher whose definitions live in the
            // app's linked dylib. Match the actual executable of that bundle.
            if let product = NativePreviewStaging.productBundle(containing: file),
               Bundle(url: product)?.executableURL?.resolvingSymlinksInPath() == file,
               let app = targets.first(where: { candidate in
                   guard candidate.debugDylibEnabled, let output = candidate.outputURL else { return false }
                   return NativePreviewStaging.productBundle(containing: output)?.resolvingSymlinksInPath() == product
               }), let image = app.outputURL, try NativePreviewBinary.isDynamicLibrary(at: image, architecture: host.architecture) {
                return image
            }
            // A bundle can be independent of its external loader. Check the
            // built imports because -U can defer a missing symbol until launch.
            if let output = host.outputURL, let binary = try NativePreviewBinary.file(at: output, architecture: host.architecture),
               binary.symbols64?.contains(where: { $0.nlist.symbolDescription?.libraryOrdinalType == .executable_ordinal }) == true {
                throw NativePipelineRequired(reason: "The snippet needs symbols from the bundle loader \(file.lastPathComponent). Select a scheme that also builds the loader.")
            }
            return nil
        }
        let stage = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let image = stage.appendingPathComponent(file.lastPathComponent + ".dylib")
        try await NativePreviewStaging.withLinkFiles(in: stage) { auxiliary in
            let inputs = try target.linkedInputs()
            let output = try NativePreviewStaging.stagedOutput(for: target, inputs: inputs, in: auxiliary, fallback: image)
            let command = try NativePreviewStaging.stagedLinkCommand(target, arguments: inputs.driverArguments,
                output: output, directory: auxiliary,
                linkerArguments: ["-dylib", "-install_name", image.path, "-headerpad_max_install_names"]) { $0 }
            do {
                try await process.runCompiler(command, responseFile: auxiliary.appendingPathComponent("Loader.rsp"),
                    sdk: sdk, directory: target.driverDirectory)
            } catch NativeRuntimeError.invocation(let reason) {
                throw NativePipelineRequired(reason: "Could not link the bundle loader \(file.lastPathComponent) for the snippet. \(reason)")
            }
            if output != image { try FileManager.default.copyItem(at: output, to: image) }
        }
        return image
    }

    @MainActor
    private func linkSnippet(selection: NativePreviewStaging.Selection, hostInputs: NativePreviewBuild.Target.LinkInputs,
                             loader: URL?, platform: NativePreviewPlatform, simulatorSections: [String: Data],
                             entry: String, driver: URL, replacement: Replacement, executable: URL, plugin: URL?,
                             paths: NativePreviewBuildInputs.CompilerPaths, process: NativePreviewProcess) async throws -> NativePreviewStaging.LinkedPreviewImage {
        let target = selection.source
        let compiler = target.compilerCommand.arguments
        guard let index = compiler.firstIndex(of: "-target"), compiler.indices.contains(index + 1),
              let sdk = compiler.firstIndex(of: "-sdk"), compiler.indices.contains(sdk + 1) else {
            throw NativePipelineRequired(reason: "The Swift compilation command did not specify a target and SDK for the snippet.")
        }
        var driverArguments = ["--sdk", platform.sdk, "swiftc", "-target", compiler[index + 1], "-sdk", paths.physical(compiler[sdk + 1]),
            "-parse-as-library", "-module-name", entry, driver.path, "-lc++"]
        // A consumer's link command distinguishes linked products from targets
        // built only for ordering. Only standalone targets need a synthetic link.
        let hosted = selection.host.outputURL != target.outputURL
        let owners = hosted ? [selection.host, target] : [target]
        let supplemental = hosted ? [] : target.dependencies
        let runtimeIndex = driverArguments.endIndex
        var sanitizers = NativePreviewStaging.sanitizers(for: owners)
        var inputsInOrder: [URL] = []
        if compiler.contains("-profile-generate") { driverArguments.append("-profile-generate") }
        let dependencies = try NativePreviewStaging.staticLinkInputs(for: supplemental)
        var linked = dependencies.merged.union(replacement.originals)
        // Object descriptions include constituents of relocatable products.
        // Replay only direct inputs, substituting the new object once.
        for owner in owners {
            if let output = owner.outputURL { linked.insert(output.resolvingSymlinksInPath()) }
        }
        var arguments: [String] = []
        var eagerLoadOptions: [Int] = []
        var finalOutput = selection.host.outputURL?.path
        var runPaths: Set<String> = ["/usr/lib/swift"]
        func addRunPath(_ path: String) {
            if runPaths.insert(path).inserted { arguments += ["-rpath", path] }
        }
        var searchPaths: Set<String> = []
        var imagePaths: [(framework: Bool, url: URL)] = []
        func addSearchPath(_ path: (argument: String, url: URL), stagingOnly: Bool = false) {
            let physical = paths.physical(path.url.path)
            let option = path.argument == "-L" ? "-L" : "-F"
            if searchPaths.insert(option + physical).inserted {
                imagePaths.append((option == "-F", URL(filePath: physical)))
                if !stagingOnly { arguments += [option, physical] }
            }
            if !stagingOnly { addRunPath(physical) }
        }
        var libraries: [URL] = []
        func locate(_ file: URL) throws {
            if try NativePreviewBinary.isDynamicLibrary(at: file, architecture: target.architecture) {
                libraries.append(file)
            }
        }
        let substitutions = replacement.files
        let products = ([target] + selection.intermediates).compactMap(\.outputURL)
        var archiveNames: Set<URL> = []
        let directory = driver.deletingLastPathComponent()
        for owner in owners {
            let inputs = try owner.outputURL == selection.host.outputURL ? hostInputs : owner.linkedInputs()
            let output = owner.outputURL?.resolvingSymlinksInPath()
            let archive = output.flatMap { replacement.archives[$0] }
            if archive == nil { inputsInOrder += inputs.files }
            let flags = inputs.arguments.map(\.value)
            if let output, replacement.partialTraces[output] != nil {
                // Autolink directives in the combined object still need the
                // source target's search paths at the final link.
                for path in owner.searchPaths(in: flags) { addSearchPath(path) }
                continue
            }
            if inputs.linksObjectiveCRuntime {
                driverArguments += ["-Xclang-linker", "-fobjc-link-runtime"]
            }
            for (index, flag) in flags.enumerated() {
                // OTHER_LDFLAGS can select a runtime independently of the
                // scheme. Preserve driver options in order, including opt-outs.
                let destination = inputs.arguments[index].destination
                if destination == .driver || destination == .clang, NativePreviewBuild.Target.isClangRuntimeOption(flag) {
                    driverArguments += ["-Xclang-linker", flag]
                } else if destination == .driver, flag == "-profile-generate", !compiler.contains(flag) {
                    driverArguments += ["-Xclang-linker", "-fprofile-instr-generate"]
                } else if destination == .driver, flag.hasPrefix("-sanitize=") || flag == "-sanitize-stable-abi" {
                    driverArguments += ["-Xclang-linker", "-f" + flag.dropFirst()]
                } else if flag == "-ObjC" || flag == "-all_load" {
                    eagerLoadOptions.append(arguments.count)
                    arguments.append(flag)
                } else if ["-noall_load", "-dead_strip", "-dead_strip_dylibs",
                    "-search_dylibs_first", "-search_paths_first", "-search_in_sparse_frameworks", "-export_dynamic", "-no_exported_symbols",
                    "-flat_namespace", "-force_flat_namespace", "-twolevel_namespace", "-ignore_auto_link"].contains(flag) {
                    arguments += [flag]
                } else if flag == "-rdynamic" {
                    // Clang translates this driver option before invoking ld.
                    arguments.append("-export_dynamic")
                } else if flag == "-final_output", flags.indices.contains(index + 1) {
                    finalOutput = flags[index + 1]
                } else if ["-u", "-U", "-undefined", "-exported_symbol", "-unexported_symbol", "-init", "-image_suffix", "-ignore_auto_link_library",
                           "-sectalign", "-client_name", "-stack_size", "-stack_addr", "-duplicate_symbols",
                           "-arch_variant_lto_cache_mismatch", "-poison_symbol",
                           "-add_empty_section", "-rename_section", "-rename_segment"].contains(flag) {
                    let end = index + NativePreviewBuild.Target.nonInputOperandCount(for: flag)
                    if flags.indices.contains(end) { arguments += flags[index...end] }
                } else if ["-exported_symbols_list", "-unexported_symbols_list"].contains(flag),
                          flags.indices.contains(index + 1), let list = owner.url(for: flags[index + 1]) {
                    arguments += [flag, paths.physical(list.path)]
                } else if ["-move_to_ro_segment", "-move_to_rw_segment"].contains(flag),
                          flags.indices.contains(index + 2), let list = owner.url(for: flags[index + 2]) {
                    arguments += [flag, flags[index + 1], paths.physical(list.path)]
                } else if flag == "-sectcreate", flags.indices.contains(index + 3),
                          let file = owner.url(for: flags[index + 3]) {
                    let segment = flags[index + 1], name = flags[index + 2]
                    // The executable receives both entitlement sections from
                    // the built app. A plug-in still needs its own sections.
                    if plugin == nil, segment == "__TEXT", simulatorSections[name] != nil { continue }
                    let path = try NativePreviewStaging.sectionInput(paths.physical(file.path), segment: segment,
                        name: name, target: owner, directory: directory)
                    arguments += [flag, segment, name, path]
                } else if flag == "-alias", flags.indices.contains(index + 2) {
                    // Xcode's debug dylib entry point belongs to the app launcher.
                    if flags[index + 2] != "___debug_main_executable_dylib_entry_point" {
                        arguments += [flag, flags[index + 1], flags[index + 2]]
                    }
                } else if flag == "-alias_list" || flag == "-poison_symbols_list", flags.indices.contains(index + 1),
                          let list = owner.url(for: flags[index + 1]) {
                    arguments += [flag, paths.physical(list.path)]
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
            if let archive {
                linked.formUnion(archive.members)
                continue
            }
            let compiled = try await compileLinkSources(of: owner, inputs: inputs, substituting: substitutions,
                in: driver.deletingLastPathComponent(), sdk: platform.sdk, process: process)
            // An unrecognized ld option can have a non-file operand (a size
            // or section name). Consult the completed link only when needed.
            lazy var recordedInputs = owner.recordedLinkInputs(in: flags)
            let previouslyLinked = linked
            for item in inputs.items {
                if case .file(_, "-bundle_loader", _) = item {
                    if let loader {
                        libraries.append(loader)
                        arguments += ["-needed_library", loader.path]
                    }
                    continue
                }
                let path = item.file?.resolvingSymlinksInPath()
                if let path, let archive = replacement.archives[path] {
                    guard let file = archive.file else { continue }
                    switch item {
                    case .file(_, let option, _):
                        if let option, option != "-filelist" { arguments.append(option) }
                        arguments.append(file.path)
                    case .library(let library):
                        if let named = library.file { archiveNames.insert(named) }
                        arguments += library.linkerArguments
                    }
                    continue
                }
                if let path, let object = substitutions[path] ?? compiled[path] {
                    if linked.insert(object).inserted { arguments.append(object.path) }
                    continue
                }
                if let path, previouslyLinked.contains(path) { continue }
                switch item {
                case .file(let file, let option, let operand):
                    if let option, option != "-filelist" { arguments.append(option) }
                    else {
                        var directory: ObjCBool = false
                        // An object containing only initializers can disappear
                        // without causing a link error, even with no .o suffix.
                        guard unsafe FileManager.default.fileExists(atPath: file.path, isDirectory: &directory) else {
                            if let recordedInputs, !recordedInputs.contains(file.standardizedFileURL) { continue }
                            throw NativePipelineRequired(reason: "The build did not retain the link input \(file.path) for \(owner.buildableName).")
                        }
                        guard !directory.boolValue, try ["o", "a", "dylib", "tbd", "bc"].contains(file.pathExtension)
                            || NativePreviewBinary.isStaticLibrary(at: file, architecture: target.architecture)
                            || NativePreviewBinary.isDynamicLibrary(at: file, architecture: target.architecture) else { continue }
                    }
                    if option == "-filelist" {
                        let list = driver.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                        try Data((file.path + "\n").utf8).write(to: list)
                        arguments += ["-filelist", list.path]
                    } else {
                        arguments.append((operand ?? file).path)
                    }
                case .library(let library):
                    arguments += library.linkerArguments
                }
                if let file = item.file, let path, linked.insert(path).inserted { try locate(file) }
            }
        }
        let deferred = try await deferredMembers(in: selection, replacement: replacement, entry: entry,
            directory: directory, sdk: platform.sdk, process: process)
        arguments += deferred.files.map(\.path)
        var supplementalArchive: URL?
        if selection.intermediates.isEmpty, let output = target.outputURL?.resolvingSymlinksInPath(),
           let archive = replacement.archives[output] {
            // Autolinks find the replacement through its staged search path.
            // A positional copy would load every member twice under -all_load.
            if !archive.linkedByHost, let file = archive.file {
                if hosted && !eagerLoadOptions.isEmpty { supplementalArchive = file.resolvingSymlinksInPath() }
                else { arguments.append(file.path) }
            }
        } else if replacement.archives.isEmpty, replacement.partialTraces.isEmpty, linked.insert(replacement.object).inserted {
            arguments.append(replacement.object.path)
        }
        if let autolinks = replacement.autolinks { arguments.append(autolinks.path) }
        var sectionArguments: [String] = []
        for (name, data) in simulatorSections.sorted(by: { $0.key < $1.key }) {
            let section = directory.appendingPathComponent(name)
            try data.write(to: section)
            sectionArguments += ["-sectcreate", "__TEXT", name, section.path]
        }
        if plugin == nil { arguments += sectionArguments }
        for owner in owners {
            for path in try owner.compilerSearchPaths { addSearchPath(path) }
        }
        for path in dependencies.searchPaths { addSearchPath(path) }
        // A standalone archive or relocatable object has no final driver
        // command. Its autolinks still use the consumer's search environment.
        if !hosted, !target.inheritedLibraryPaths.isEmpty, let output = target.outputURL,
           try NativePreviewBinary.isStaticLibrary(at: output, architecture: target.architecture) {
            for directory in target.inheritedLibraryPaths {
                if let path = target.url(for: directory) { addSearchPath(("-L", path)) }
            }
        }
        for library in dependencies.libraries { arguments += library.linkerArguments }
        func link(_ file: URL) throws {
            guard linked.insert(file.resolvingSymlinksInPath()).inserted else { return }
            arguments += [file.path]
            try locate(file)
        }
        for file in supplemental.compactMap(\.outputURL) + dependencies.files {
            inputsInOrder.append(file)
            try link(file)
        }
        // ld also infers the client name for restricted libraries from the
        // original output name, which can differ from the temporary executable.
        if let finalOutput { arguments += ["-final_output", finalOutput] }
        // Keep the target's @main available to the snippet, but start execution at the snippet itself.
        if plugin != nil {
            arguments.append("-bundle")
        } else {
            arguments += ["-e", "_" + entry]
        }
        // The launcher and the Swift driver have separate outputs. Both must
        // finish before the bundle can be staged and signed.
        async let launcher: Void = { @MainActor [sectionArguments] in
            guard let plugin else { return }
            try await buildPluginLauncher(entry: entry, plugin: plugin, executable: executable,
                directory: directory, target: compiler[index + 1], sdk: platform.sdk, sdkRoot: paths.physical(compiler[sdk + 1]),
                linkerArguments: sectionArguments, process: process)
        }()
        arguments.append("-headerpad_max_install_names")
        // Keep the launcher's object after the Swift driver exits. Clang's
        // printed job supplies the SDK, target and runtime libraries for ld.
        let map = directory.appendingPathComponent("Driver.json")
        let object = directory.appendingPathComponent("Driver.o")
        try JSONEncoder().encode([driver.path: ["object": object.path]]).write(to: map)
        let response = directory.appendingPathComponent("Link.rsp")
        let marker = "@" + response.lastPathComponent
        let trace = directory.appendingPathComponent("Link.log")
        let hasDependencies = !target.dependencies.isEmpty || selection.dependencyTargets.contains { candidate in
            candidate.outputURL != target.outputURL && candidate.outputURL != selection.host.outputURL
        }
        if hasDependencies { arguments.append("-why_load") }
        var earlierLoads = (Array(replacement.partialTraces.values) + [deferred.trace]).joined(separator: "\n") + "\n"
        // A previously built -r dependency has no member trace in the final
        // link. Replay only its link in isolation, once per snippet build.
        var partialTraces = replacement.partialTraces
        var traceFailures: [String] = []
        func traceFailed(_ file: URL, _ error: any Error) throws {
            if error is CancellationError || error is NativePreviewProcess.TerminationFailure { throw error }
            try Task.checkCancellation()
            // A completed product remains usable after its intermediates or
            // file lists are removed. Report discovery failures if linking fails.
            let message = "Could not trace \(file.path): \(error)"
            if !traceFailures.contains(message) { traceFailures.append(message) }
        }
        func partialTrace(_ dependency: NativePreviewBuild.Target, file: URL) async throws -> String {
            if let trace = partialTraces[file] { return trace }
            let stage = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
                let partial = try await partialLink(dependency, directory: stage, sdk: platform.sdk, process: process)
                partialTraces[file] = partial.trace
                return partial.trace
            } catch {
                try traceFailed(file, error)
                partialTraces[file] = ""
                return ""
            }
        }
        func linkFailure(_ diagnostic: String) -> NativeRuntimeError {
            .invocation(([diagnostic] + traceFailures).joined(separator: "\n"))
        }
        driverArguments += ["-output-file-map", map.path, "-Xclang-linker", "-###",
                            "-Xclang-linker", "-Wl," + marker, "-o", (plugin ?? executable).path]
        var plannedLink: [String]?
        while true {
            let prefix = try replacement.namedInputSearchFlags(aliases: archiveNames, products: products, paths: imagePaths, flags: arguments)
            var linkArguments = arguments
            if let supplementalArchive {
                // A host that links individual objects never sees the rest of
                // this archive. Ask ld which members only the snippet needs,
                // then restore the host's loading policy for the actual link.
                for index in eagerLoadOptions.reversed() { linkArguments.remove(at: index) }
                linkArguments.append(supplementalArchive.path)
                if !hasDependencies { linkArguments.append("-why_load") }
            }
            if plannedLink == nil {
                var command = driverArguments
                if !sanitizers.isEmpty {
                    command.insert(contentsOf: ["-Xclang-linker", "-fsanitize=" + sanitizers.joined(separator: ",")], at: runtimeIndex)
                }
                // The original inputs already include LIBRARY_PATH in Clang's order.
                let plan = directory.appendingPathComponent("Driver.log")
                _ = try await process.run("/usr/bin/xcrun", command, environment: ["LIBRARY_PATH": ""],
                    directory: directory, errorLog: plan)
                try await launcher
                let output = try String(contentsOf: plan, encoding: .utf8)
                plannedLink = output.split(whereSeparator: \.isNewline).lazy
                    .map { NativePreviewBuildInputs.splitArguments(String($0), shellQuoted: false) }
                    .first { $0.first?.hasSuffix("/ld") == true && $0.contains(marker) }
            }
            var linker = plannedLink ?? []
            // swiftc puts its runtime directories first. A Clang project can
            // search its own libraries before those with the same SDK names.
            if NativePreviewBuildInputs.ResponseFileSyntax.driver(selection.host.linkCommandLine) != .swiftDriver {
                linkArguments += linker.filter { $0.hasPrefix("-L") }
                linker.removeAll { $0.hasPrefix("-L") }
            }
            guard let index = linker.firstIndex(of: marker) else {
                throw NativePipelineRequired(reason: "The compiler did not return the snippet's linker command.")
            }
            // The project may disable autolinking even for Swift concurrency.
            // Supply the temporary driver's own requirements explicitly, leaving
            // the exclusions in effect for all of the project's objects.
            let ignoreAll = arguments.contains("-ignore_auto_link")
            if ignoreAll || arguments.contains("-ignore_auto_link_library") {
                let exclusions = Set(zip(arguments, arguments.dropFirst()).compactMap { flag, name in
                    flag == "-ignore_auto_link_library" ? name : nil
                })
                let image = try MachOFile(url: object)
                for directive in image.loadCommands.infos(of: LoadCommand.linkerOption) {
                    let options = directive.options(in: image)
                    guard let last = options.last else { continue }
                    let name = last.hasPrefix("-l") ? String(last.dropFirst(2)) : last
                    if ignoreAll || exclusions.contains(name) { linkArguments += options }
                }
            }
            linker.replaceSubrange(index...index, with: prefix + linkArguments)
            do {
                try await process.runCompiler(linker, responseFile: response, directory: directory, errorLog: trace)
                if let file = supplementalArchive {
                    let log = String(decoding: try Data(contentsOf: trace), as: UTF8.self)
                    var loads: [ArchiveLoad] = []
                    for line in log.split(whereSeparator: \.isNewline) {
                        guard let load = ArchiveLoad(line, architecture: target.architecture), load.file == file else { continue }
                        loads.append(load)
                        earlierLoads += line + "\n"
                    }
                    arguments += try extract(loads, architecture: target.architecture, in: directory).map(\.path)
                    supplementalArchive = nil
                    continue
                }
                // A prebuilt dylib may need another library at launch even if
                // the first link could resolve all its direct inputs.
                if hasDependencies {
                    let settings = try await linkedSettings(for: inputsInOrder, in: selection, replacement: replacement,
                        diagnostic: earlierLoads + String(decoding: Data(contentsOf: trace), as: UTF8.self),
                        partialTrace: partialTrace, traceFailed: traceFailed)
                    for path in settings.paths { addSearchPath(path, stagingOnly: true) }
                }
                return .init(url: plugin ?? executable, searchPaths: imagePaths, linkInputs: libraries)
            } catch NativeRuntimeError.invocation(let diagnostic) {
                if loader == nil, let file = hostInputs.bundleLoader, diagnostic.contains("Undefined symbols") {
                    throw NativePipelineRequired(reason: "Could not link the snippet without its bundle loader \(file.lastPathComponent). \(diagnostic)")
                }
                // A snippet can be the first caller of an archive member. Only
                // retry this link if it needs additional settings from its inputs.
                guard hasDependencies, diagnostic.contains("Undefined symbols") || diagnostic.contains("auto-linked") else {
                    throw linkFailure(diagnostic)
                }
                let settings = try await linkedSettings(for: inputsInOrder, in: selection, replacement: replacement,
                    diagnostic: earlierLoads + diagnostic, partialTrace: partialTrace, traceFailed: traceFailed)
                let previous = (searchPaths.count, sanitizers.count)
                if diagnostic.contains("auto-linked") {
                    for path in settings.paths { addSearchPath(path) }
                }
                for runtime in NativePreviewStaging.sanitizers(for: settings.targets, requiredBy: diagnostic) where !sanitizers.contains(runtime) {
                    sanitizers.append(runtime)
                }
                guard (searchPaths.count, sanitizers.count) != previous else { throw linkFailure(diagnostic) }
                if sanitizers.count != previous.1 { plannedLink = nil }
            }
        }
    }
}
