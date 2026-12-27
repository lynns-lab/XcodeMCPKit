import Foundation

/// Reads the input side of one completed native build; generated descriptions and depfiles are discovery data.
struct NativePreviewBuildInputs {
    struct Inputs: Equatable {
        let files: Set<URL>
        let missing: Set<URL>
        let generatedPaths: Set<URL>
        let discoveryFiles: Set<URL>
        let generatedFiles: Set<URL>
        let generatedMissingFiles: Set<URL>

        init(files: Set<URL>, missing: Set<URL>, generatedPaths: Set<URL> = [], discoveryFiles: Set<URL> = []) {
            self.generatedPaths = generatedPaths
            self.discoveryFiles = discoveryFiles
            self.files = NativePreviewBuildInputs.removingGeneratedPaths(from: files, generatedPaths: discoveryFiles)
            self.missing = NativePreviewBuildInputs.removingGeneratedPaths(from: missing, generatedPaths: discoveryFiles)
                .subtracting(self.files)
            generatedFiles = self.files.subtracting(
                NativePreviewBuildInputs.removingGeneratedPaths(from: self.files, generatedPaths: generatedPaths))
            generatedMissingFiles = self.missing.subtracting(
                NativePreviewBuildInputs.removingGeneratedPaths(from: self.missing, generatedPaths: generatedPaths))
        }
    }

    static func removingGeneratedPaths(from files: Set<URL>, generatedPaths: Set<URL>) -> Set<URL> {
        guard !files.isEmpty, !generatedPaths.isEmpty else { return files }
        let paths = Set(generatedPaths.map { file in
            var path = file.standardizedFileURL.path
            path.makeContiguousUTF8()
            return path
        })
        return files.filter { file in
            // Non-filesystem source identifiers remain subject to the caller's input validation.
            guard file.isFileURL, file.path.hasPrefix("/") else { return true }
            var path = file.standardizedFileURL.path
            // Foundation path strings can retain UTF-16 storage; keep ancestor lookups in Swift's native storage.
            path.makeContiguousUTF8()
            while true {
                if paths.contains(path) { return false }
                guard path != "/", let slash = path.lastIndex(of: "/") else { return true }
                if slash == path.startIndex { path = "/" }
                else { path.removeSubrange(slash...) }
            }
        }
    }

    // A driver can compile additional sources while linking a product.
    // Auxiliary files produced by that compilation belong to the original build.
    private static let llvmOutputOptions: Set<Substring> = [
        "stack-usage-file", "info-output-file", "save-ir", "save-irgen", "save-sil", "sil-stats-output-file",
        "as-secure-log-file", "ir-dump-directory", "module-summary-dot-file", "print-on-crash-path", "opt-bisect-print-ir-path",
        "dot-cfg-dir",
        "lowertypetests-write-summary", "wholeprogramdevirt-write-summary", "lto-pass-remarks-output", "lto-stats-file",
    ]

    typealias ForwardedArgument = (value: String, slots: [Int])

    static func llvmOutputSlots(in values: [ForwardedArgument]) -> IndexSet {
        var removed = IndexSet()
        var options = values.makeIterator()
        while let argument = options.next() {
            let option = argument.value.drop(while: { $0 == "-" })
            // Without -dot-cfg-dir the reporter still writes passes.html in the working directory.
            if option == "print-changed=dot-cfg" || option == "print-changed=dot-cfg-quiet" {
                removed.formUnion(IndexSet(argument.slots))
                continue
            }
            let name = option.prefix { $0 != "=" }
            guard llvmOutputOptions.contains(name) else { continue }
            if name.endIndex == argument.value.endIndex {
                guard let path = options.next() else { continue }
                removed.formUnion(IndexSet(path.slots))
            }
            removed.formUnion(IndexSet(argument.slots))
        }
        return removed
    }

    // LLVM sees one stream even when the option and its path came through
    // different forwarding flags. Keep the original slots so other arguments
    // (including the rest of a comma-separated -Wp or -Wa list) stay in place.
    static func isolateForwardedOutputs(in command: inout [String], assemblerLog: URL? = nil) {
        guard command.contains(where: { $0 == "-Xllvm" || $0 == "-mllvm" || $0.hasPrefix("-mllvm=")
            || $0.hasPrefix("-Xclang=-mllvm") || $0.hasPrefix("-Xclangas=-mllvm")
            || (($0.hasPrefix("-Wp,") || $0.hasPrefix("-Wa,")) && $0.contains("mllvm"))
            || (assemblerLog != nil && $0.hasPrefix("-") && $0.contains("-as-secure-log-file")) }) else { return }
        var removed = IndexSet()
        var lists: [(slots: [Int], prefix: String, parts: Range<Int>)] = []
        let originalCount = command.count
        func collect(_ arguments: some Sequence<ForwardedArgument>) -> [ForwardedArgument] {
            var preprocessor: [ForwardedArgument] = []
            var frontend: [ForwardedArgument] = []
            var llvm: [ForwardedArgument] = []
            var forwarded: [Substring: [ForwardedArgument]] = [:]
            var iterator = arguments.makeIterator()
            while let argument = iterator.next() {
                let value = argument.value
                guard value.hasPrefix("-") else { continue }
                if value == "-as-secure-log-file", let assemblerLog,
                   let operand = iterator.next(), let slot = operand.slots.last {
                    // .secure_log_unique requires a log even for a temporary object.
                    let prefix = command[slot].dropLast(operand.value.count)
                    command[slot] = prefix + assemblerLog.path
                    continue
                }
                if value.hasPrefix("-Wp,") || value.hasPrefix("-Wa,") {
                    let start = command.count
                    command += value.dropFirst(4).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                    let parts = start..<command.count
                    lists.append((argument.slots, String(value.prefix(4)), parts))
                    let elements = parts.map { (command[$0], [$0]) }
                    if value.hasPrefix("-Wp,") { preprocessor += elements }
                    else { forwarded["-Xassembler", default: []] += elements }
                    continue
                }
                let option = value.prefix { $0 != "=" }
                switch option {
                case "-Xllvm", "-mllvm", "-Xfrontend", "-Xcc", "-Xclang", "-Xclangas", "-Xassembler", "-Xpreprocessor", "-Xclang-linker", "-Xlinker": break
                default: guard option.hasPrefix("-Xarch_") else { continue }
                }
                let operand: ForwardedArgument
                if option.endIndex != value.endIndex {
                    operand = (String(value[value.index(after: option.endIndex)...]), argument.slots)
                } else if let next = iterator.next() {
                    operand = (next.value, argument.slots + next.slots)
                } else { continue }
                switch option {
                case "-Xlinker": continue // Filtered after the drivers combine their linker arguments.
                case "-Xllvm", "-mllvm": llvm.append(operand)
                case "-Xfrontend", "-Xclang": frontend.append(operand)
                case "-Xpreprocessor": preprocessor.append(operand)
                default: forwarded[option, default: []].append(operand)
                }
            }
            for values in forwarded.values { removed.formUnion(llvmOutputSlots(in: collect(values))) }
            // The drivers put forwarded frontend arguments before their
            // own LLVM options. Clang passes preprocessor arguments first.
            if preprocessor.isEmpty && frontend.isEmpty { return llvm }
            return collect(preprocessor + frontend) + llvm
        }
        let llvm = collect(command.enumerated().lazy.map { (value: $0.element, slots: [$0.offset]) })
        removed.formUnion(llvmOutputSlots(in: llvm))
        for list in lists.reversed() {
            let kept = list.parts.filter { !removed.contains($0) }
            if kept.isEmpty { removed.formUnion(IndexSet(list.slots)) }
            else if let slot = list.slots.last {
                command[slot] = list.prefix + kept.map { command[$0] }.joined(separator: ",")
            }
        }
        removed.remove(integersIn: originalCount..<command.count)
        command.removeSubrange(originalCount...)
        for range in removed.rangeView.reversed() { command.removeSubrange(range) }
    }

    static func swiftAuxiliaryOutputOperands(_ option: String) -> Int? {
        let name = option.prefix { $0 != "=" }
        let operands = name.endIndex == option.endIndex ? 1 : 0
        switch name {
        case "-serialize-diagnostics-path", "-dependency-scan-serialize-diagnostics-path", "-supplementary-output-file-map",
             "-output-file-map", "-index-store-path",
             "-index-unit-output-path", "-index-unit-output-path-filelist", "-ir-output-path", "-sil-output-path",
             "-ir-output-dir", "-sil-output-dir", "-serialize-breaking-changes-path", "-dependency-scan-cache-path",
             "-module-cache-path", "-sdk-module-cache-path", "-clang-scanner-module-cache-path",
             "-stats-output-dir", "-scanner-output-dir", "-save-optimization-record-path", "-save-optimization-record-passes",
             "-dump-api-path", "-dump-migration-states-dir", "-pch-output-dir":
            return operands
        // Verification can write fixes to the input path even through a Swift VFS overlay.
        case "-verify-apply-fixes", "-emit-localized-strings", "-save-optimization-record", "-save-temps", "-emit-dependencies",
             "-emit-reference-dependencies", "-serialize-diagnostics", "-emit-symbol-graph", "-emit-module",
             "-emit-objc-header", "-emit-module-interface", "-emit-tbd", "-emit-module-summary",
             "-emit-api-descriptor", "-emit-digester-baseline", "-emit-loaded-module-trace":
            return 0
        default:
            if name.hasPrefix("-emit-") && (name.hasSuffix("-path") || name.hasSuffix("-dir")) { return operands }
            return nil
        }
    }

    static func clangAuxiliaryOutputOperands(_ option: String) -> Int? {
        switch option {
        case "-dependency-file", "-dependency-dot", "-module-dependency-dir", "-serialize-diagnostic-file",
             "-index-store-path", "-index-unit-output-path",
             "-coverage-notes-file", "-coverage-data-file", "-split-dwarf-output", "-opt-record-file", "-stats-file",
             "-diagnostic-log-file", "-header-include-file", "-stack-usage-file", "-dumpdir", "-dsym-dir",
             "-MJ", "-MF", "-MT", "-MQ", "-serialize-diagnostics", "--serialize-diagnostics", "-gen-cdb-fragment-path":
            return 1
        case "-fixit", "-fixit-recompile", "-MMD", "-MD", "-MP", "-MV", "-save-temps", "--save-temps", "-fsave-optimization-record",
             "-ftime-trace", "-save-stats", "-fmodule-output", "-emit-symbol-graph", "--emit-extension-symbol-graphs":
            return 0
        default:
            if ["-fixit=", "-MJ", "-MF", "-MT", "-MQ", "-dsym-dir", "-fproc-stat-report=", "-save-temps=", "--save-temps=", "-ftime-trace=",
                "-stats-file=", "-save-stats=", "-fsave-optimization-record=", "-foptimization-record-",
                "-fdiagnostics-add-output=", "-dump-minimization-hints=", "-fthin-link-bitcode=", "-fmodule-output=", "-fmodules-cache-path=",
                "-fverify-debuginfo-preserve-export=", "--emit-source-metadata=", "--source-metadata-list=", "--symbol-graph-dir=",
                "-coverage-notes-file=", "-coverage-data-file="].contains(where: option.hasPrefix) {
                return 0
            }
            return nil
        }
    }

    // Clang collects preprocessor and frontend arguments in separate passes.
    // A file option and its operand can span multiple forwarding options.
    struct ClangForwardedArguments {
        private var skipOperand = false

        mutating func keep(_ value: String) -> Bool {
            if skipOperand { skipOperand = false; return false }
            guard let count = clangAuxiliaryOutputOperands(value) else { return true }
            skipOperand = count > 0
            return false
        }

        mutating func preprocessorOptions(_ argument: String) -> String? {
            let values = argument.dropFirst("-Wp,".count).split(separator: ",", omittingEmptySubsequences: false)
            // Clang handles a leading -MD or -MMD as a driver request for a
            // dependency file. Other -Wp values go to the preprocessor verbatim.
            if values.first == "-MD" || values.first == "-MMD" { return nil }
            let kept = values.filter { keep(String($0)) }
            return kept.isEmpty ? nil : "-Wp," + kept.joined(separator: ",")
        }
    }

    static func clangSelector(_ selector: String, appliesTo architecture: String) -> Bool {
        selector == "-Xarch_" + architecture || selector == "-Xarch_host"
    }

    // The driver forwards -Xfrontend arguments before ordinary -Xcc pairs.
    // The two halves of a forwarded pair can have driver options between them.
    static func importerArguments(in command: [String]) -> (arguments: [(index: Int, slots: IndexSet)], positions: IndexSet) {
        var frontend: [(Int, IndexSet)] = []
        var driver: [(Int, IndexSet)] = []
        var positions = IndexSet()
        var pending: Range<Int>?
        var indices = command.indices.makeIterator()
        while let index = indices.next() {
            let option = command[index]
            guard option == "-Xcc" || option == "-Xfrontend", let value = indices.next() else { continue }
            let pair = index..<(value + 1)
            var slots = IndexSet(integersIn: pair)
            if option == "-Xcc" {
                driver.append((value, slots))
            } else if let forwarded = pending {
                pending = nil
                slots.insert(integersIn: forwarded)
                frontend.append((value, slots))
            } else {
                if command[value] == "-Xcc" { pending = pair }
                continue
            }
            positions.formUnion(slots)
        }
        return (frontend + driver, positions)
    }

    // Swift's importer receives the -Xcc values as one Clang command.
    static func removeImporterOutputs(from command: inout [String], directory: URL?, architecture: String,
                                      tracking configuration: inout ClangConfiguration, allowingImplicitModules: Bool = false,
                                      driver: [String]? = nil) throws {
        var importer = importerArguments(in: command)
        if command.contains(where: ClangConfiguration.isOption) {
            let values = importer.arguments.map { command[$0.index] }
            if let first = importer.positions.first, values.contains(where: ClangConfiguration.isOption) {
                let expanded = try configuration.expand(values[...], driver: driver ?? command, directory: directory, linking: false)
                for range in importer.positions.rangeView.reversed() { command.removeSubrange(range) }
                let flags = (expanded.head + expanded.arguments).flatMap { ["-Xcc", $0] }
                command.insert(contentsOf: flags, at: first)
                importer = importerArguments(in: command)
            }
        }
        var removed = IndexSet()
        var selector: (name: String, slots: IndexSet)?
        var forwarding: (option: String, slots: IndexSet)?
        var skipDriverOperand = false
        var frontend = ClangForwardedArguments()
        var preprocessor = ClangForwardedArguments()
        for (value, slots) in importer.arguments {
            let argument = command[value]
            // Clang scopes exactly one argument. The two -Xcc pairs can
            // have unrelated Swift options between them.
            if argument.hasPrefix("-Xarch_"), selector == nil, forwarding == nil, !skipDriverOperand {
                selector = (argument, slots)
                continue
            }
            defer { selector = nil }
            // An inactive -Xclang or -Xpreprocessor does not consume a following option.
            if let selector, !clangSelector(selector.name, appliesTo: architecture) { continue }
            if argument == "-Xclang" || argument == "-Xpreprocessor" {
                forwarding = (argument, slots)
                continue
            }
            defer { forwarding = nil }
            let joined = argument.hasPrefix("-Xclang=")
            if forwarding != nil || joined {
                let option = joined ? String(argument.dropFirst("-Xclang=".count)) : argument
                if forwarding?.option == "-Xpreprocessor" ? preprocessor.keep(option) : frontend.keep(option) { continue }
                if let forwarding { removed.formUnion(forwarding.slots) }
            } else if skipDriverOperand { skipDriverOperand = false }
            else if argument.hasPrefix("-Wp,") {
                if let flags = preprocessor.preprocessorOptions(argument) {
                    command[value] = flags
                    continue
                }
            }
            else if let count = clangAuxiliaryOutputOperands(argument) { skipDriverOperand = selector == nil && count > 0 }
            else if !allowingImplicitModules || !["-fno-implicit-modules", "-fno-implicit-module-maps"].contains(argument) { continue }
            if let selector { removed.formUnion(selector.slots) }
            removed.formUnion(slots)
        }
        for range in removed.rangeView.reversed() { command.removeSubrange(range) }
    }

    enum ResponseFileSyntax: Equatable {
        case llvmGNU, swiftDriver

        static func driver(_ command: [String]) -> Self {
            guard let path = command.first, command.dropFirst().first != "-frontend" else { return .llvmGNU }
            let tool = URL(filePath: path).lastPathComponent
            return tool == "swiftc" || tool == "swift" ? .swiftDriver : .llvmGNU
        }
    }

    // The overlay must name the compiler's virtual input. File reads and the separate
    // linker invocation need the physical paths supplied for diagnostic replay.
    struct CompilerPaths {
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

    // Swift exposes the virtual input paths of cached builds through #filePath.
    // Keep those names and their mappings without reusing the old module graph.
    static func restoreSourcePaths(from cached: [String], in command: inout [String]) throws {
        guard cached.contains("-cache-replay-prefix-map") else { return }
        let clang = importerArguments(in: cached).positions
        let swift = cached.indices.filter { !clang.contains($0) }.map { cached[$0] }
        let paths = CompilerPaths(swift)
        guard !paths.prefixes.isEmpty else { return }
        var sources: [String: String] = [:]
        for file in swift where file.hasSuffix(".swift") {
            let physical = paths.physical(file)
            if file != physical { sources[physical] = file }
        }
        for index in command.indices {
            if let file = sources[command[index]] { command[index] = file }
        }
        for index in swift.indices {
            let flag = swift[index]
            switch flag {
            case "-primary-file", "-primary-filelist", "-filelist":
                guard let target = command.firstIndex(of: flag), command.indices.contains(target + 1),
                      swift.indices.contains(index + 1) else { continue }
                command[target + 1] = swift[index + 1]
            case "-cache-replay-prefix-map", "-vfsoverlay":
                let end = index + (flag == "-vfsoverlay" ? 1 : 2)
                guard swift.indices.contains(end) else {
                    throw NativeRuntimeError.unsupportedContract("Missing operand for \(flag) in Xcode's cached compiler command")
                }
                command += swift[index...end]
            default: continue
            }
        }
    }

    struct CompilerCommand {
        var arguments: [String]
        let workingDirectory: URL?
        var responseFileSyntax: ResponseFileSyntax? = nil
        var importerConfiguration = ClangConfiguration()
    }

    private struct Manifest: Decodable {
        let commands: [String: Command]
        let nodes: [String: Node]?
    }

    private struct Node: Decodable {
        let isVirtual: Bool?
        let isCommandTimestamp: Bool?
        let isDirectory: Bool?
        let isDirectoryStructure: Bool?
        let isMutated: Bool?

        enum CodingKeys: String, CodingKey {
            case isVirtual = "is-virtual"
            case isCommandTimestamp = "is-command-timestamp"
            case isDirectory = "is-directory"
            case isDirectoryStructure = "is-directory-structure"
            case isMutated = "is-mutated"
        }
    }

    private struct Command: Decodable {
        let tool: String
        let inputs: [String]?
        let outputs: [String]
        let args: [String]?
        let deps: Paths?
        let dependencyStyle: String?
        let workingDirectory: String?
        let description: String?
        let alwaysOutOfDate: Bool?

        func permitsBuildReuse(immutableRoots: [URL]) -> Bool {
            guard alwaysOutOfDate == true else { return true }
            // This sentinel varies only with the native build command, which is fixed for retained builds.
            if tool == "link-assetcatalog", description == "LinkAssetCatalogSignature" { return true }
            guard tool == "shell", let arguments = args, arguments.count >= 2,
                  arguments[0].hasPrefix("/"), arguments[1].hasPrefix("/"),
                  URL(filePath: arguments[0]).lastPathComponent == "clang-stat-cache" else { return false }
            // The SDK cache cannot change compilation inputs when both its tool and SDK are immutable.
            return arguments.prefix(2).allSatisfy { path in
                let input = URL(filePath: path).standardizedFileURL
                return immutableRoots.contains { root in
                    input.pathComponents.starts(with: root.standardizedFileURL.pathComponents)
                        && input.resolvingSymlinksInPath().pathComponents.starts(
                            with: root.resolvingSymlinksInPath().pathComponents)
                }
            }
        }

        enum CodingKeys: String, CodingKey {
            case tool, inputs, outputs, args, deps, description
            case dependencyStyle = "deps-style"
            case workingDirectory = "working-directory"
            case alwaysOutOfDate = "always-out-of-date"
        }
    }

    private struct Paths: Decodable {
        let values: [String]
        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) { values = [value] }
            else { values = try container.decode([String].self) }
        }
    }

    private struct ClangScan {
        let moduleOutput: String?
        let files: [String]
        let directories: [String]
        let modules: [String]
        let workingDirectory: URL
        let scanningArguments: [String]

        init(_ data: Data) throws {
            var reader = ClangScanReader(bytes: Array(data))
            // Swift Build's known layouts differ in directory dependencies and include-tree ID order.
            let fieldCount = try reader.arrayCount()
            guard fieldCount == 10 || fieldCount == 11 else { throw Unsupported.inputDescription }
            if fieldCount == 11 { _ = try reader.strings() } // Transitive include-tree CAS IDs.
            guard try reader.arrayCount() == 2 else { throw Unsupported.inputDescription }
            let kind = try reader.integer()
            moduleOutput = try reader.optionalString()
            guard (kind == 0 && moduleOutput == nil) || (kind == 1 && moduleOutput != nil) else {
                throw Unsupported.inputDescription
            }
            files = try reader.strings()
            directories = fieldCount == 11 ? try reader.strings() : []
            _ = try reader.optionalString() // Include-tree CAS ID.
            modules = try reader.strings()
            workingDirectory = URL(filePath: try absolutePath(reader.string()).path, directoryHint: .isDirectory)
            let commandCount = try reader.arrayCount()
            for _ in 0..<commandCount {
                guard try reader.arrayCount() == 2 else { throw Unsupported.inputDescription }
                _ = try reader.optionalString() // Compile-command cache key.
                _ = try reader.strings()
            }
            scanningArguments = try reader.strings()
            if fieldCount == 10 { _ = try reader.strings() } // Transitive include-tree CAS IDs.
            _ = try reader.strings() // Transitive compile-command cache keys.
            try reader.boolean()
            guard reader.isAtEnd else { throw Unsupported.inputDescription }
        }
    }

    /// Reads only the MessagePack types used by the native Clang DependencyInfo record.
    private struct ClangScanReader {
        let bytes: [UInt8]
        private var offset = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var isAtEnd: Bool { offset == bytes.count }

        private mutating func byte() throws -> UInt8 {
            guard offset < bytes.count else { throw Unsupported.inputDescription }
            defer { offset += 1 }
            return bytes[offset]
        }

        private mutating func unsigned(_ count: Int) throws -> UInt64 {
            var value: UInt64 = 0
            for _ in 0..<count { value = (value << 8) | UInt64(try byte()) }
            return value
        }

        mutating func integer() throws -> Int {
            let marker = try byte()
            if marker <= 0x7f { return Int(marker) }
            guard marker == 0xd3 else { throw Unsupported.inputDescription }
            return Int(Int64(bitPattern: try unsigned(8)))
        }

        mutating func arrayCount() throws -> Int {
            let marker = try byte()
            let count: Int
            switch marker {
            case 0x90...0x9f: count = Int(marker & 0x0f)
            case 0xdc: count = Int(try unsigned(2))
            case 0xdd: count = Int(try unsigned(4))
            default: throw Unsupported.inputDescription
            }
            guard count <= bytes.count - offset else { throw Unsupported.inputDescription }
            return count
        }

        mutating func string() throws -> String {
            let marker = try byte()
            let count: Int
            switch marker {
            case 0xa0...0xbf: count = Int(marker & 0x1f)
            case 0xd9: count = Int(try unsigned(1))
            case 0xda: count = Int(try unsigned(2))
            case 0xdb: count = Int(try unsigned(4))
            default: throw Unsupported.inputDescription
            }
            guard count <= bytes.count - offset,
                  let value = String(bytes: bytes[offset..<(offset + count)], encoding: .utf8) else {
                throw Unsupported.inputDescription
            }
            offset += count
            return value
        }

        mutating func optionalString() throws -> String? {
            guard offset < bytes.count else { throw Unsupported.inputDescription }
            if bytes[offset] == 0xc0 { offset += 1; return nil }
            return try string()
        }

        mutating func strings() throws -> [String] {
            let count = try arrayCount()
            return try (0..<count).map { _ in try string() }
        }

        mutating func boolean() throws {
            let marker = try byte()
            guard marker == 0xc2 || marker == 0xc3 else { throw Unsupported.inputDescription }
        }
    }

    private enum Unsupported: Error { case inputDescription }

    static func files(manifest manifestURL: URL, compilerCommands: [CompilerCommand] = [],
                      immutableRoots: [URL] = [], read: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> Inputs? {
        do {
            var descriptions: [URL: Data] = [:]
            func readDescription(_ url: URL) throws -> Data {
                if let data = descriptions[url] { return data }
                let data = try read(url)
                descriptions[url] = data
                return data
            }
            var dependencyPaths: [URL?: [String: URL]] = [:]
            func resolveDependencyPath(_ path: String, relativeTo directory: URL?) throws -> URL {
                let context = path.hasPrefix("/") ? nil : directory
                if let url = dependencyPaths[context]?[path] { return url }
                let url = try pathURL(path, relativeTo: directory)
                dependencyPaths[context, default: [:]][path] = url
                return url
            }
            let manifest = try JSONDecoder().decode(Manifest.self, from: readDescription(manifestURL))
            guard !manifest.commands.isEmpty,
                  manifest.commands.values.allSatisfy({ $0.permitsBuildReuse(immutableRoots: immutableRoots) }) else {
                throw Unsupported.inputDescription
            }
            func filesystemNode(_ path: String) throws -> URL? {
                let node = manifest.nodes?[path]
                guard node?.isVirtual != true, node?.isCommandTimestamp != true else { return nil }
                return try absoluteNode(path)
            }
            let orderingDirectories = try Set(manifest.commands.values.filter { $0.tool == "create-build-directory" }
                .flatMap(\.outputs).filter { path in
                    let node = manifest.nodes?[path]
                    guard node?.isMutated == true, node?.isDirectory != true, node?.isDirectoryStructure != true,
                          !path.hasSuffix("/") else { return false }
                    return try filesystemNode(path) != nil
                })
            let produced = try Set(manifest.commands.values.flatMap(\.outputs).compactMap { path in
                try filesystemNode(path)
            })
            let linkedAssetCatalogInputs = try manifest.commands.values.filter {
                $0.tool == "link-assetcatalog" && !($0.deps?.values.isEmpty ?? true)
            }.map { command in
                try Set((command.inputs ?? []).compactMap { try filesystemNode($0) })
            }
            var linkedAssetCatalogDependencies: Set<URL> = []
            for command in manifest.commands.values {
                guard command.tool == "shell", command.dependencyStyle == "dependency-info",
                      let arguments = command.args,
                      let executable = arguments.first, executable.hasPrefix("/"),
                      URL(filePath: executable).lastPathComponent == "actool" else { continue }
                func argument(after option: String) -> String? {
                    guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else { return nil }
                    return arguments[index + 1]
                }
                guard let outputPath = argument(after: "--compile"),
                      let dependencyPath = argument(after: "--export-dependency-info") else { continue }
                let directory = try command.workingDirectory.map { URL(filePath: try absolutePath($0).path, directoryHint: .isDirectory) }
                let output = try pathURL(outputPath, relativeTo: directory)
                let dependency = try pathURL(dependencyPath, relativeTo: directory)
                let commandInputs = try Set((command.inputs ?? []).compactMap { try filesystemNode($0) })
                let commandOutputs = try Set(command.outputs.compactMap { try filesystemNode($0) })
                let declaredDependencies = try Set((command.deps?.values ?? []).map { try pathURL($0, relativeTo: directory) })
                guard commandOutputs.contains(output),
                      declaredDependencies.contains(dependency),
                      linkedAssetCatalogInputs.contains(where: { $0.contains(output) && commandInputs.isSubset(of: $0) }) else { continue }
                // The native link action copies the selected actool variant's dependency info to its own depfile.
                linkedAssetCatalogDependencies.insert(dependency)
            }
            let clangScanOutputs = try Set(manifest.commands.values.filter { $0.tool == "clang-scan-modules" }
                .flatMap(\.outputs).compactMap { try filesystemNode($0) })
            var nativeClangScans: Set<URL> = []
            let swiftCommands = manifest.commands.values.filter {
                $0.tool == "swift-driver-compilation" || $0.tool == "swift-driver-compilation-requirement"
            }
            let swiftObjectOutputs = try Set(swiftCommands.flatMap(\.outputs).compactMap { path -> URL? in
                guard let url = try filesystemNode(path), url.pathExtension == "o" else { return nil }
                return url
            })
            var swiftModuleOutputsByInput: [URL: Set<URL>] = [:]
            for command in swiftCommands {
                let moduleOutputs = try Set(command.outputs.compactMap { path -> URL? in
                    guard let url = try filesystemNode(path), url.pathExtension == "swiftmodule" else { return nil }
                    return url
                })
                for path in command.inputs ?? [] {
                    if let url = try filesystemNode(path) {
                        swiftModuleOutputsByInput[url, default: []].formUnion(moduleOutputs)
                    }
                }
            }
            var parsedSwiftMaps: Set<URL> = []
            var inputs: Set<URL> = []
            var missing: Set<URL> = []
            var dependencyFiles: Set<URL> = []
            var responseFiles: Set<URL> = []
            for command in manifest.commands.values {
                // These native tools group or order work without consuming the input contents.
                if command.tool != "phony", command.tool != "mkdir", command.tool != "create-build-directory" {
                    for path in command.inputs ?? [] where !orderingDirectories.contains(path) {
                        if let url = try filesystemNode(path) { inputs.insert(url) }
                    }
                }
                let directory = try command.workingDirectory.map {
                    URL(filePath: try absolutePath($0).path, directoryHint: .isDirectory)
                }
                if let paths = command.deps?.values {
                    guard !paths.isEmpty else { throw Unsupported.inputDescription }
                    for path in paths {
                        let url = try pathURL(path, relativeTo: directory)
                        if linkedAssetCatalogDependencies.contains(url) { continue }
                        dependencyFiles.insert(url)
                        let data = try readDescription(url)
                        switch (command.dependencyStyle, command.tool) {
                        case ("makefile", _):
                            inputs.formUnion(try makefileDescription(data, relativeTo: directory, resolvePath: resolveDependencyPath).inputs)
                        case ("dependency-info", _), (nil, "linker"), (nil, "embed-swift-stdlib"),
                             (nil, "link-assetcatalog"):
                            let dependencies = try dependencyInfoInputs(data, relativeTo: directory)
                            inputs.formUnion(dependencies.files)
                            missing.formUnion(dependencies.missing)
                        default: throw Unsupported.inputDescription
                        }
                    }
                }
                if command.tool == "ccompile", command.deps == nil {
                    let scans = try Set((command.inputs ?? []).compactMap { try filesystemNode($0) })
                        .intersection(clangScanOutputs)
                    guard !scans.isEmpty else { throw Unsupported.inputDescription }
                    nativeClangScans.formUnion(scans)
                }
                if command.tool == "swift-driver-compilation" || command.tool == "swift-driver-compilation-requirement" {
                    let objectOutputs = try Set(command.outputs.compactMap { path -> URL? in
                        guard let url = try filesystemNode(path), url.pathExtension == "o" else { return nil }
                        return url
                    })
                    var candidates: [(URL, [String: [String: String]])] = []
                    for path in command.inputs ?? [] {
                        guard let url = try filesystemNode(path), url.pathExtension == "json" else { continue }
                        let data = try readDescription(url)
                        guard let map = try? JSONDecoder().decode([String: [String: String]].self, from: data) else { continue }
                        let mappedObjects = try Set(map.values.compactMap { entry in
                            try entry["object"].map { try pathURL($0, relativeTo: directory) }
                        })
                        if !mappedObjects.isEmpty, mappedObjects.isSubset(of: swiftObjectOutputs),
                           objectOutputs.isSubset(of: mappedObjects) { candidates.append((url, map)) }
                    }
                    guard candidates.count == 1, let (mapURL, map) = candidates.first else {
                        throw Unsupported.inputDescription
                    }
                    if parsedSwiftMaps.insert(mapURL).inserted {
                        dependencyFiles.insert(mapURL)
                        let mappedObjects = try Set(map.values.compactMap { entry in
                            try entry["object"].map { try pathURL($0, relativeTo: directory) }
                        })
                        let moduleOutputs = swiftModuleOutputsByInput[mapURL, default: []]
                        var coveredOutputs: Set<URL> = []
                        func loadDependencies(_ path: String) throws {
                            let url = try pathURL(path, relativeTo: directory)
                            dependencyFiles.insert(url)
                            let rule = try makefileDescription(readDescription(url), relativeTo: directory, resolvePath: resolveDependencyPath)
                            inputs.formUnion(rule.inputs)
                            coveredOutputs.formUnion(try rule.targets.map { try pathURL($0, relativeTo: directory) })
                        }
                        for entry in map.values {
                            if let path = entry["dependencies"] { try loadDependencies(path) }
                        }
                        guard mappedObjects.isSubset(of: coveredOutputs) else { throw Unsupported.inputDescription }
                        // WMO can emit modules in the primary job; its map still lists an unused split-job depfile.
                        if moduleOutputs.isEmpty || !moduleOutputs.isSubset(of: coveredOutputs) {
                            for entry in map.values {
                                if let path = entry["emit-module-dependencies"] { try loadDependencies(path) }
                            }
                        }
                        guard moduleOutputs.isSubset(of: coveredOutputs) else { throw Unsupported.inputDescription }
                    }
                }
                if let arguments = command.args, arguments.contains("-c") {
                    try collectResponseFiles(arguments, relativeTo: directory, read: readDescription, into: &responseFiles)
                }
            }
            var pendingClangScans = nativeClangScans.map { (url: $0, moduleOutput: Optional<URL>.none) }
            var parsedClangScans: [URL: ClangScan] = [:]
            while let next = pendingClangScans.popLast() {
                let scan: ClangScan
                let newlyRead: Bool
                if let existing = parsedClangScans[next.url] { scan = existing; newlyRead = false }
                else {
                    scan = try ClangScan(readDescription(next.url))
                    parsedClangScans[next.url] = scan
                    dependencyFiles.insert(next.url)
                    newlyRead = true
                }
                guard try scan.moduleOutput.map({ try absolutePath($0) }) == next.moduleOutput else {
                    throw Unsupported.inputDescription
                }
                guard newlyRead else { continue }
                let directory = scan.workingDirectory
                inputs.formUnion(try (scan.files + scan.directories).map { try pathURL($0, relativeTo: directory) })
                for path in scan.modules {
                    let module = try pathURL(path, relativeTo: directory)
                    inputs.insert(module)
                    // Swift Build stores each PCM's own file and module dependencies beside it.
                    pendingClangScans.append((module.deletingPathExtension().appendingPathExtension("scan"), module))
                }
                if next.moduleOutput == nil {
                    // Module records can repeat another scan's argv with an intentionally ignored CWD.
                    try collectResponseFiles(scan.scanningArguments, relativeTo: directory, syntax: .llvmGNU,
                        read: readDescription, into: &responseFiles)
                }
            }
            for command in compilerCommands {
                inputs.formUnion(command.importerConfiguration.files)
                missing.formUnion(command.importerConfiguration.missing)
                try collectResponseFiles(command.arguments, relativeTo: command.workingDirectory,
                    syntax: command.responseFileSyntax, read: readDescription, into: &responseFiles)
            }
            inputs.formUnion(responseFiles)
            let discoveryFiles = dependencyFiles.union([manifestURL.standardizedFileURL])
            func tracked(_ files: Set<URL>) -> Set<URL> {
                files.filter { input in
                    !immutableRoots.contains { root in
                        input.pathComponents.starts(with: root.standardizedFileURL.pathComponents)
                            && input.resolvingSymlinksInPath().pathComponents.starts(
                                with: root.resolvingSymlinksInPath().pathComponents)
                    }
                }
            }
            return Inputs(files: tracked(inputs), missing: tracked(missing), generatedPaths: produced.union(discoveryFiles),
                discoveryFiles: discoveryFiles)
        } catch {
            // Failure to certify inputs disables reuse; the completed native build remains usable.
            return nil
        }
    }

    /// LLVM/GCC dependency rules, including escaped spaces, punctuation, dollars, continuations and phony rules.
    static func makefileInputs(_ data: Data, relativeTo directory: URL?) throws -> Set<URL> {
        try makefileDescription(data, relativeTo: directory, resolvePath: pathURL).inputs
    }

    private static func makefileDescription(_ data: Data, relativeTo directory: URL?,
                                            resolvePath: (String, URL?) throws -> URL) throws -> (inputs: Set<URL>, targets: Set<String>) {
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else {
            throw Unsupported.inputDescription
        }
        let characters = Array(text)
        var index = 0
        var token = ""
        var targets: [String] = []
        var dependencies: [String] = []
        var inDependencies = false
        var ruleCount = 0
        var result: Set<URL> = []
        var outputTargets: Set<String> = []
        func flush() {
            guard !token.isEmpty else { return }
            if inDependencies { dependencies.append(token) }
            else { targets.append(token) }
            token = ""
        }
        func finishRule() throws {
            flush()
            if targets.isEmpty, dependencies.isEmpty, !inDependencies { return }
            guard inDependencies, !targets.isEmpty else { throw Unsupported.inputDescription }
            for dependency in dependencies { result.insert(try resolvePath(dependency, directory)) }
            outputTargets.formUnion(targets)
            targets = []
            dependencies = []
            inDependencies = false
            ruleCount += 1
        }
        while index < characters.count {
            let character = characters[index]
            index += 1
            switch character {
            case "\\":
                guard index < characters.count else { throw Unsupported.inputDescription }
                let next = characters[index]
                index += 1
                if next == "\n" || next == "\r\n" { flush() }
                else { token.append(next) }
            case "$":
                guard index < characters.count, characters[index] == "$" else { throw Unsupported.inputDescription }
                index += 1
                token.append("$")
            case ":":
                guard !inDependencies else { throw Unsupported.inputDescription }
                flush()
                inDependencies = true
            case " ", "\t": flush()
            case "\n", "\r\n": try finishRule()
            case "#":
                flush()
                while index < characters.count && characters[index] != "\n" && characters[index] != "\r\n" { index += 1 }
            default: token.append(character)
            }
        }
        try finishRule()
        guard ruleCount > 0 else { throw Unsupported.inputDescription }
        return (result, outputTargets)
    }

    // Xcode declares the objects that it also writes into the linker's
    // auxiliary file. A user-supplied file list has no such guarantee.
    static func declaredLinkInputs(for list: URL, record: URL, manifest: URL) -> [String]? {
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifest)),
              manifest.commands.values.contains(where: { $0.tool == "auxiliary-file" && $0.outputs.contains(list.path) }),
              let inputs = manifest.commands.values.first(where: {
                  $0.deps?.values.contains(record.path) == true && $0.inputs?.contains(list.path) == true
              })?.inputs else { return nil }
        return inputs.filter { $0.hasPrefix("/") && $0 != list.path }
    }

    static func dependencyInfoInputs(_ data: Data, relativeTo directory: URL?) throws -> Inputs {
        let bytes = Array(data)
        var index = 0
        var versionSeen = false
        var result: Set<URL> = []
        var missing: Set<URL> = []
        while index < bytes.count {
            let kind = bytes[index]
            index += 1
            let begin = index
            while index < bytes.count && bytes[index] != 0 { index += 1 }
            guard index < bytes.count, let value = String(bytes: bytes[begin..<index], encoding: .utf8) else {
                throw Unsupported.inputDescription
            }
            index += 1
            switch kind {
            case 0:
                guard !versionSeen, !value.isEmpty else { throw Unsupported.inputDescription }
                versionSeen = true
            case 0x10:
                guard versionSeen else { throw Unsupported.inputDescription }
                result.insert(try pathURL(value, relativeTo: directory))
            case 0x11:
                guard versionSeen else { throw Unsupported.inputDescription }
                missing.insert(try pathURL(value, relativeTo: directory))
            case 0x40:
                guard versionSeen else { throw Unsupported.inputDescription }
            default: throw Unsupported.inputDescription
            }
        }
        guard versionSeen else { throw Unsupported.inputDescription }
        return Inputs(files: result, missing: missing)
    }

    private static func collectResponseFiles(_ arguments: [String], relativeTo directory: URL?,
        syntax suppliedSyntax: ResponseFileSyntax? = nil, read: (URL) throws -> Data,
        into files: inout Set<URL>, visiting: Set<URL> = []) throws {
        guard arguments.contains(where: { $0.hasPrefix("@") }) else { return }
        let syntax: ResponseFileSyntax
        if let suppliedSyntax { syntax = suppliedSyntax }
        else {
            switch arguments.first.map({ URL(filePath: $0).lastPathComponent }) {
            case "clang", "clang++", "swift-frontend": syntax = .llvmGNU
            case "swift", "swiftc":
                guard !arguments.contains("-frontend"), !arguments.contains("-disallow-use-new-driver") else {
                    throw Unsupported.inputDescription
                }
                syntax = .swiftDriver
            default: throw Unsupported.inputDescription
            }
        }
        for argument in arguments where argument.hasPrefix("@") {
            let url = try pathURL(String(argument.dropFirst()), relativeTo: directory)
            guard !visiting.contains(url) else { throw Unsupported.inputDescription }
            files.insert(url)
            let nested = try responseArguments(read(url), syntax: syntax)
            try collectResponseFiles(nested, relativeTo: directory, syntax: syntax, read: read, into: &files,
                visiting: visiting.union([url]))
        }
    }

    // Clang adds configuration arguments before the command line, except for
    // $-prefixed options that follow the linker inputs. Asking the driver to
    // print its jobs can itself truncate files named by the configuration.
    struct ClangConfiguration {
        var files: Set<URL> = []
        var missing: Set<URL> = []

        static func isOption(_ value: String) -> Bool {
            value == "--config" || value.hasPrefix("--config=") || value.hasPrefix("--config-user-dir=")
                || value.hasPrefix("--config-system-dir=")
        }

        mutating func expand(_ command: ArraySlice<String>, driver: [String], directory: URL?, linking: Bool = true) throws
            -> (head: [String], arguments: ArraySlice<String>) {
            guard command.contains(where: Self.isOption) else { return ([], command) }
            let executable = driver.first.map { URL(filePath: $0, relativeTo: directory) }
            func searchPath(_ option: String) -> URL? {
                guard let value = command.last(where: { $0.hasPrefix(option) })?.dropFirst(option.count),
                      !value.isEmpty else { return nil }
                return URL(filePath: (String(value) as NSString).expandingTildeInPath, directoryHint: .isDirectory, relativeTo: directory)
            }
            let paths = [searchPath("--config-user-dir="), searchPath("--config-system-dir="),
                         executable?.deletingLastPathComponent()].compactMap { $0 }
            func find(_ name: String) -> URL? {
                for path in paths {
                    let file = path.appendingPathComponent(name).standardizedFileURL
                    if FileManager.default.fileExists(atPath: file.path) { return file }
                    missing.insert(file)
                }
                return nil
            }
            func resolve(_ name: String, relativeTo base: URL?) throws -> URL {
                if name.contains("/") { return URL(filePath: name, relativeTo: base).absoluteURL }
                guard let file = find(name) else {
                    throw NativePipelineRequired(reason: "Could not locate Clang configuration file \(name).")
                }
                return file
            }
            func options(_ values: ArraySlice<String>, onConfig: (String) throws -> Void) throws -> [String] {
                var remaining: [String] = []
                var arguments = values.makeIterator()
                while let argument = arguments.next() {
                    if argument == "--config" {
                        guard let name = arguments.next() else {
                            throw NativeRuntimeError.unsupportedContract("Missing argument for --config.")
                        }
                        try onConfig(name)
                    } else if argument.hasPrefix("--config=") {
                        try onConfig(String(argument.dropFirst("--config=".count)))
                    } else if !Self.isOption(argument) {
                        remaining.append(argument)
                        if argument.hasPrefix("-Xarch_") || ["-Xlinker", "-Xclang", "-Xpreprocessor", "-Xassembler", "-mllvm"].contains(argument),
                           let value = arguments.next() { remaining.append(value) }
                    }
                }
                return remaining
            }
            var configs: [URL] = []
            var remaining = try options(command) { configs.append(try resolve($0, relativeTo: directory)) }
            var defaults: [URL] = []
            if !command.contains("--no-default-config"), ProcessInfo.processInfo.environment["CLANG_NO_DEFAULT_CONFIG", default: ""].isEmpty {
                let mode = executable?.lastPathComponent == "clang++" || command.contains("--driver-mode=g++") ? "clang++" : "clang"
                let triples = Self.targetNames(driver)
                func targetConfig(_ suffix: String) -> URL? {
                    for name in triples {
                        if let file = find(name + suffix) { return file }
                    }
                    return nil
                }
                if let file = targetConfig("-" + mode + ".cfg") {
                    defaults.append(file)
                } else {
                    if let file = find(mode + ".cfg") { defaults.append(file) }
                    if let file = targetConfig(".cfg") { defaults.append(file) }
                }
                remaining.insert("--no-default-config", at: 0)
            }
            var head: [String] = []
            var tail: [String] = []
            var visiting: Set<URL> = []
            func read(_ file: URL) throws {
                let path = file.resolvingSymlinksInPath()
                guard visiting.insert(path).inserted else {
                    throw NativeRuntimeError.invocation("Recursive Clang configuration file: \(file.path)")
                }
                defer { visiting.remove(path) }
                files.insert(file.standardizedFileURL)
                let base = file.deletingLastPathComponent()
                let text = try String(contentsOf: file, encoding: .utf8)
                let lines = text.replacingOccurrences(of: "\\\r\n", with: "").replacingOccurrences(of: "\\\n", with: "")
                for line in lines.split(whereSeparator: \.isNewline) where line.first(where: { !$0.isWhitespace }) != "#" {
                    for token in splitArguments(String(line), shellQuoted: false) {
                        let option = token.replacingOccurrences(of: "<CFGDIR>", with: base.path)
                        if option.hasPrefix("@") {
                            try read(URL(filePath: String(option.dropFirst()), relativeTo: base).absoluteURL)
                        } else if option.hasPrefix("--config=") {
                            try read(resolve(String(option.dropFirst("--config=".count)), relativeTo: base))
                        } else if option.hasPrefix("$"), option.count > 1 {
                            tail.append(String(option.dropFirst()))
                        } else {
                            head.append(option)
                        }
                    }
                }
            }
            for file in defaults + configs { try read(file) }
            // Within a file LLVM expands only --config= and @. Replaying the
            // separate spelling as a command-line option would load a new file.
            head = try options(head[...]) { _ in }
            if linking { remaining += try options(tail[...]) { _ in } }
            isolateForwardedOutputs(in: &head)
            isolateForwardedOutputs(in: &remaining)
            return (head, remaining[...])
        }

        // Clang tries a versioned target, then its major version and unversioned OS.
        private static func targetNames(_ driver: [String]) -> [String] {
            var target: String?
            var args = driver.makeIterator()
            while let flag = args.next() {
                if flag == "-target" { target = args.next() }
                if flag.hasPrefix("--target=") { target = String(flag.dropFirst("--target=".count)) }
            }
            guard let target else { return [] }
            var parts = target.components(separatedBy: "-")
            guard parts.count >= 3, let dot = parts[2].firstIndex(of: ".") else { return [target] }
            let version = parts[2][..<dot].drop { !$0.isNumber }
            // LLVM canonicalizes the OS name only for the shorter forms.
            let os = String(parts[2].prefix { !$0.isNumber })
            parts[2] = os == "macos" ? "macosx" : os
            let unversioned = parts.joined(separator: "-")
            parts[2] += version
            return [target, parts.joined(separator: "-"), unversioned]
        }
    }

    static func writeResponseArguments(_ values: some Sequence<String>, to file: URL, syntax: ResponseFileSyntax) throws {
        // Staging can combine separate -Wl arguments into a single linker
        // command, including LLVM options for link-time optimization.
        var arguments = Array(values)
        isolateForwardedOutputs(in: &arguments, assemblerLog: file.appendingPathExtension("as.log"))
        let flags = arguments.map { argument in
            var escaped = argument.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            if syntax == .swiftDriver { escaped = escaped.replacingOccurrences(of: "'", with: "\\'") }
            return "\"" + escaped + "\""
        }
        try flags.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    static func responseArguments(_ data: Data, syntax: ResponseFileSyntax) throws -> [String] {
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else {
            throw Unsupported.inputDescription
        }
        if syntax == .swiftDriver {
            // Swift's Darwin driver tokenizes individual lines, with comments and shell-quote toggling.
            return text.split { $0 == "\n" || $0 == "\r\n" }.flatMap { line -> [String] in
                if line.hasPrefix("//") { return [] }
                var tokens: [String] = []
                var token = ""
                var escaped = false
                var quoted = false
                for character in line {
                    if escaped { token.append(character); escaped = false }
                    else if character == "\\" { escaped = true }
                    else if character == "\"" || character == "'" { quoted.toggle() }
                    else if character.isWhitespace && !quoted {
                        if !token.isEmpty { tokens.append(token); token = "" }
                    } else { token.append(character) }
                }
                if !token.isEmpty { tokens.append(token) }
                return tokens
            }
        }
        return splitArguments(text, shellQuoted: false)
    }

    // Swift prints jobs as shell-escaped arguments. A backslash inside
    // single quotes is literal there, unlike in LLVM response files.
    static func splitArguments(_ text: String, shellQuoted: Bool) -> [String] {
        var result: [String] = []
        var token = ""
        var quote: Unicode.Scalar?
        var escaped = false
        var hasToken = false
        // LLVM GNU tokenization preserves escaped newlines and splits only ASCII space/tab/CR/LF.
        for character in text.unicodeScalars {
            if escaped {
                token.unicodeScalars.append(character)
                escaped = false
                hasToken = true
            } else if character == "\\", !shellQuoted || quote != "'" { escaped = true }
            else if shellQuoted, character == "#", quote == nil, !hasToken { break }
            else if let current = quote {
                if character == current { quote = nil }
                else { token.unicodeScalars.append(character) }
                hasToken = true
            } else if character == "\"" || character == "'" { quote = character; hasToken = true }
            else if character == " " || character == "\t" || character == "\r" || character == "\n" {
                if hasToken { result.append(token); token = ""; hasToken = false }
            } else { token.unicodeScalars.append(character); hasToken = true }
        }
        if escaped { token.append("\\"); hasToken = true }
        if hasToken { result.append(token) }
        return result
    }

    private static func absoluteNode(_ path: String) throws -> URL? {
        if path.hasPrefix("<"), path.hasSuffix(">") { return nil }
        return try absolutePath(path)
    }

    private static func absolutePath(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw Unsupported.inputDescription }
        let normalized = URL(filePath: path).standardizedFileURL
        // XCBuild directory-tree nodes can name a file output with a trailing slash.
        return URL(filePath: normalized.path, directoryHint: .notDirectory)
    }

    private static func pathURL(_ path: String, relativeTo directory: URL?) throws -> URL {
        guard !path.isEmpty, !path.utf8.contains(0) else { throw Unsupported.inputDescription }
        if path.hasPrefix("/") { return try absolutePath(path) }
        guard let directory else { throw Unsupported.inputDescription }
        let base = URL(filePath: directory.path, directoryHint: .isDirectory)
        return try absolutePath(URL(filePath: path, relativeTo: base).standardizedFileURL.absoluteURL.path)
    }
}
