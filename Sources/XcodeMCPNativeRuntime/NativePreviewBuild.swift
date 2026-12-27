import ABIBridge
import ABIBridgeCore
import ABIBridgeCore.Backend
import Foundation
import XcodeMCPWire

@safe
package struct SwiftLinkOptions: Codable {
    var operands: [String: UInt] = [:]
    var joinedOptionsStartingWithL: [String] = []

    // A longer option spelling takes precedence over a joined library name.
    func isLibrary(_ argument: String) -> Bool {
        argument.hasPrefix("-l") && operands[argument] == nil
            && !joinedOptionsStartingWithL.contains(where: { argument.hasPrefix($0) })
    }

    @MainActor
    static func load(using executable: URL, installation: NativeXcodeInstallation) async throws -> Self {
        try await NativePreviewTool.withStagedDirectory(in: FileManager.default.temporaryDirectory) { directory in
            let process = NativePreviewProcess(installation: installation, artifacts: directory)
            do {
                let data = try await process.run(executable.path, ["--developer-dir", installation.developerDirectory.path,
                    "--print-swift-link-options"])
                return try JSONDecoder().decode(Self.self, from: Data(data.utf8))
            } catch NativeRuntimeError.invocation(let diagnostic) {
                // The isolated helper also reports unsupported option table ABIs through its exit status.
                throw NativePipelineRequired(reason: "Could not read the Swift driver's linker options. \(diagnostic)")
            } catch let error as DecodingError {
                throw NativePipelineRequired(reason: "Could not decode the Swift driver's linker options. \(error)")
            }
        }
    }

    // The driver can compile additional sources while linking. Its option
    // table distinguishes those inputs from paths consumed by compiler flags.
    @MainActor
    package static func read(from installation: NativeXcodeInstallation) throws -> Self {
        let runtime = ABIRuntime.shared
        let libraries = installation.developerDirectory.appendingPathComponent("Toolchains/XcodeDefault.xctoolchain/usr/lib")
        // The driver's rpath assumes it runs inside the toolchain's bin directory.
        let support = unsafe dlopen(libraries.appendingPathComponent("libSwiftToolsSupport.dylib").path, RTLD_LAZY | RTLD_LOCAL)
        defer { if let support = unsafe support { _ = unsafe dlclose(support) } }
        let driver = libraries.appendingPathComponent("libSwiftDriver.dylib")
        let type = try runtime.resolveAndWait(.swift(.type("SwiftOptions.Option")), in: .path(driver))
        let array = try runtime.resolveAndWait(.swift(.type("Swift.Array", genericArguments: [.type(type)])))
        let getter = try type.resolveAndWait(
            .swift(.staticGetter("allOptions.getter : [SwiftOptions.Option]", as: (() -> NativeSwiftValue).self, valueABIs: [array: .pointer])))
        let options = try unsafe getter.unsafeInvoke()
        return try options.withCopy { value -> SwiftLinkOptions in
            guard let options = value as? [Any] else {
                throw NativeRuntimeError.unsupportedContract("Swift's driver option table is not an array.")
            }
            var result = SwiftLinkOptions()
            for option in options {
                let fields = Mirror(reflecting: option)
                guard let spelling = fields.descendant("spelling") as? String, let kind = fields.descendant("kind"),
                      let attributes = fields.descendant("attributes", "rawValue") as? UInt,
                      let count = fields.descendant("numArgs") as? UInt else {
                    throw NativeRuntimeError.unsupportedContract("Swift's driver option table has an unsupported layout.")
                }
                // SwiftOptions.OptionTable.parse omits .noDriver entries
                // before matching prefixes, so -location links libocation.
                let noDriver: UInt = 1 << 2
                if attributes & noDriver != 0 { continue }
                switch String(describing: kind) {
                case "separate", "joinedOrSeparate": result.operands[spelling] = 1
                case "multiArg": result.operands[spelling] = count
                case "flag":
                    if spelling.hasPrefix("-l") { result.operands[spelling] = 0 }
                case "joined", "commaJoined":
                    if spelling.hasPrefix("-l") { result.joinedOptionsStartingWithL.append(spelling) }
                default: break
                }
            }
            return result
        }
    }
}

@safe
@MainActor
final class NativePreviewBuild {
    struct Result {
        let targets: [Target]
        let previewRoots: [Target]
        let destinationIdentifier: String
        let previewDestinationIdentifier: String
        let platformIdentifier: String?
        let previewPlatform: NativePreviewPlatform?
        let platformName: String?
        let deviceModelName: String?
        let systemVersion: String?
        var buildStartedAt: Date? = nil
        var buildCompletedAt: Date? = nil
        var workspaceBuilder: AnyObject? = nil
        var declaredInputFiles: Set<URL>? = nil
        var missingInputFiles: Set<URL> = []
        var inputProducts: Set<URL> = []
        var generatedInputPaths: Set<URL> = []
        var generatedInputFiles: Set<URL> = []
        var generatedMissingInputFiles: Set<URL> = []
        var generatedInputExclusions: Set<URL> = []
        var inputCaptureExclusions: Set<URL> = []

        var productURLs: [URL] { targets.compactMap(\.outputURL) }
    }

    struct Target {
        let moduleName: String?
        let buildableName: String
        let sdkRoot: String
        let sdkVariant: String?
        let architecture: String
        var linkCommandLine: [String]
        let linkerWorkingDirectory: String?
        let objects: [(file: URL, sources: Set<URL>)]
        let debugDylibEnabled: Bool
        let isRunnable: Bool
        var compilerCommand = NativePreviewBuildInputs.CompilerCommand(arguments: [], workingDirectory: nil)
        var enableAddressSanitizer = false
        var enableThreadSanitizer = false
        var enableUndefinedBehaviorSanitizer = false
        var rendererEnvironment: [String: String] = [:]
        var isDynamicPackageProduct = false
        var containsPreviewSource = false
        var dependencies: [Target] = []
        var resourceURLs: [URL] = []
        var swiftLinkOptions = SwiftLinkOptions()
        var clangWorkingDirectory: URL?
        var linkConfiguration = NativePreviewBuildInputs.ClangConfiguration()
        var buildManifest: URL?
        var inheritedLibraryPaths: [String] = []

        var objectFiles: [URL] { objects.map(\.file) }
        var sourceFiles: Set<URL> { Set(objects.flatMap(\.sources)) }

        private var outputIndex: Int? {
            guard let index = linkCommandLine.lastIndex(of: "-o"), linkCommandLine.indices.contains(index + 1) else { return nil }
            return index + 1
        }

        var outputURL: URL? {
            guard let outputIndex else { return nil }
            return url(for: linkCommandLine[outputIndex])
        }

        @MainActor
        mutating func resolveLinkCommand(swiftOptions: () async throws -> SwiftLinkOptions,
                                         productDirectory: () async throws -> URL?) async throws {
            // Resolve the output before target selection and bundle staging, even
            // when the compiler driver receives its arguments in a response file.
            linkCommandLine = try expandedCommand(linkCommandLine, in: driverDirectory)
            let swift = NativePreviewBuildInputs.ResponseFileSyntax.driver(linkCommandLine) == .swiftDriver
            if swift { swiftLinkOptions = try await swiftOptions() }
            if linkCommandLine.contains(where: { $0 == "-working-directory" || $0.hasPrefix("-working-directory=")
                || NativePreviewBuildInputs.ClangConfiguration.isOption($0) }) {
                let parsed = try linkArguments(in: linkCommandLine)
                // Swift resolves its own paths before invoking Clang, while
                // Clang changes the working directory of the entire link.
                clangWorkingDirectory = parsed.clangDirectory
                linkConfiguration = parsed.configuration
                if let directory = parsed.swiftDirectory, let outputIndex, !linkCommandLine[outputIndex].hasPrefix("/") {
                    linkCommandLine[outputIndex] = commandURL(linkCommandLine[outputIndex], relativeTo: directory).path
                }
            }
            guard let outputIndex, let output = outputURL else { return }
            // Universal links write each slice into <arch>/Binary before lipo
            // installs the product. Resolve it where the consuming target links it.
            let directory = output.deletingLastPathComponent()
            if directory.lastPathComponent == "Binary", directory.deletingLastPathComponent().lastPathComponent == architecture,
               let product = try await productDirectory() {
                linkCommandLine[outputIndex] = product.appendingPathComponent(output.lastPathComponent).path
            }
        }

        func linksProduct(at product: URL) throws -> Bool {
            let productPath = product.resolvingSymlinksInPath().path
            return try linkDependencies(includingAutolinks: true).files.contains { $0.resolvingSymlinksInPath().path == productPath }
        }

        static let linkOutputOptions: Set<String> = [
            "-o", "-install_name", "-dependency_info", "-object_path_lto", "-cache_path_lto", "-cache_dir",
            "-map", "-trace_symbol_layout_file", "-dot",
        ]
        static let driverOptions: Set<String> = [
            "-target", "-target-variant", "-arch", "-isysroot", "--sysroot", "-sdk", "-module-name", "-resource-dir",
            "-I", "-isystem", "-iquote", "-include",
        ]
        private static let clangCompilerOptions: Set<String> = [
            "-D", "-U", "-include-pch", "-imacros", "-idirafter", "-iprefix",
            "-iwithprefix", "-iwithprefixbefore", "-iwithsysroot", "-iframeworkwithsysroot", "-isystem-after", "-cxx-isystem", "-stdlib++-isystem",
            "-ivfsoverlay", "-ivfsstatcache", "-vfsoverlay", "-working-directory",
            "-B", "-x", "-mllvm", "-mmlir", "-Xanalyzer", "-Xclangas",
        ]
        private static let linkTools: Set<String> = ["ld", "ld-classic", "libtool"]
        private static let noStandardLibraries: Set<String> = ["-nostdlib", "-nostdlib++", "-nodefaultlibs"]

        static func nonInputOperandCount(for option: String) -> Int {
            if driverOptions.contains(option) { return 1 }
            return switch option {
            case "-lto_library", "-L", "-F", "-iframework", "-rpath", "-alias_list",
                 "-prune_interval_lto", "-prune_after_lto", "-max_relative_cache_size_lto",
                 "-allowable_client", "-client_name", "-umbrella", "-sub_umbrella", "-sub_library", "-reexported_symbols_list",
                 "-commons", "-weak_reference_mismatches", "-max_default_common_align", "-unaligned_pointers",
                 "-arch_variant_lto_cache_mismatch", "-duplicate_symbols", "-read_only_relocs", "-multiply_defined",
                 "-poison_symbol", "-poison_symbols_list", "-dylinker_install_name", "-seg_addr_table", "-Y", "-dtrace",
                 "-deployment_target_mismatches", "-keep_duplicate", "-keep_duplicates_list", "-oso_prefix", "-dylib_file",
                 "-non_global_symbols_strip_list", "-non_global_symbols_no_strip_list", "-interposable_list", "-dirty_data_list",
                 "-u", "-U", "-undefined", "-mllvm", "-exported_symbol", "-unexported_symbol", "-exported_symbols_list", "-unexported_symbols_list",
                 "-ref-framework", "-syslibroot", "-arch_only", "-arch_variant", "-add_ast_path", "-e", "-init", "-image_suffix",
                 "-compatibility_version", "-current_version", "-dylib_compatibility_version", "-dylib_current_version",
                 "-macos_version_min", "-ios_version_min", "-macosx_version_min", "-iphoneos_version_min",
                 "-headerpad", "-stack_size", "-stack_addr", "-image_base", "-pagezero_size", "-segalign", "-order_file",
                 "-segment_order", "-final_output", "-objc_abi_version", "-why_live", "-trace_implicit_library", "-ignore_auto_link_library": 1
            case "-alias", "-rename_segment", "-add_empty_section", "-section_order", "-segaddr", "-seg_page_size",
                 "-move_to_ro_segment", "-move_to_rw_segment": 2
            case "-sectcreate", "-sectalign", "-platform_version", "-segprot", "-sectorder": 3
            case "-rename_section": 4
            default: 0
            }
        }

        struct LinkedLibrary {
            let option: String
            let name: String
            let file: URL?

            var framework: Bool { option.hasSuffix("framework") }

            var linkerArguments: [String] { framework ? [option, name] : [option + name] }

            var arguments: [String] {
                if option == "-framework" || (option == "-l" && name != "stdc++") { return linkerArguments }
                return linkerArguments.flatMap { ["-Xlinker", $0] }
            }
        }

        // Replay explicit and named inputs in the same order. Two archives
        // can define the same symbol, and a later reference can force-load one.
        enum LinkInput {
            case file(URL, option: String? = nil, operand: URL? = nil)
            case library(LinkedLibrary)

            var file: URL? {
                switch self {
                // ld decides whether a possible library is needed. Keep
                // its operand for replay even when there's no image to stage.
                case .file(let url, "-possible_library", _) where !FileManager.default.fileExists(atPath: url.path): nil
                case .file(let url, _, _): url
                case .library(let library): library.file
                }
            }
        }

        static let frameworkOptions: Set<String> = [
            "-framework", "-weak_framework", "-assert_weak_framework", "-needed_framework", "-reexport_framework",
            "-upward_framework", "-delay_framework", "-lazy_framework", "-merge_framework", "-possible_framework",
        ]
        static let fileOptions: Set<String> = [
            "-force_load", "-load_hidden", "-weak_library", "-assert_weak_library", "-needed_library", "-reexport_library",
            "-upward_library", "-delay_library", "-lazy_library", "-merge_library", "-possible_library", "-bundle_loader",
        ]

        static func libraryOption(for argument: String) -> String? {
            // ld accepts both joined library names (-lFoo) and options beginning
            // with the same letters that take a separate file or select a linker.
            guard !fileOptions.contains(argument), !frameworkOptions.contains(argument),
                  !["-lto_library", "-ld_classic", "-ld_new", "-link-objc-runtime"].contains(argument) else { return nil }
            return ["-lazy-l", "-l", "-weak-l", "-needed-l", "-reexport-l", "-upward-l", "-hidden-l", "-force-l",
                "-assert-weak-l", "-delay-l", "-merge-l", "-possible-l"].first { argument.hasPrefix($0) }
        }

        func fileListEntries(_ operand: String, recoverMembership: () -> [String]? = { nil }) throws -> [String] {
            var file = url(for: operand) ?? URL(filePath: operand)
            var prefix = ""
            // ld prefers an existing filename containing a comma over file[,dirname].
            if let comma = operand.lastIndex(of: ","), !FileManager.default.fileExists(atPath: file.path) {
                let path = String(operand[..<comma])
                file = url(for: path) ?? URL(filePath: path)
                prefix = String(operand[operand.index(after: comma)...]) + "/"
            }
            do { return try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline).map { prefix + $0 } }
            catch CocoaError.fileReadNoSuchFile {
                if let entries = recoverMembership() { return entries }
                throw NativePipelineRequired(reason: "The build did not retain the link file list \(file.path) for \(buildableName).")
            }
        }

        struct LinkInputs {
            let files: [URL]
            let searchPaths: [(framework: Bool, url: URL)]
            let items: [LinkInput]
            let arguments: [LinkArgument]
            let driverArguments: [LinkArgument]
            let swiftCompilerArguments: [String]

            var bundleLoader: URL? {
                for case .file(let file, "-bundle_loader", _) in items { return file }
                return nil
            }

            var linksObjectiveCRuntime: Bool {
                var swift = false
                var explicit = false
                var arc = false
                for index in driverArguments.indices.dropFirst() {
                    let argument = driverArguments[index]
                    // A scoped opt-out retains its -Xarch selector for replay.
                    guard argument.destination == .driver || argument.destination == .clang
                        || driverArguments[index - 1].value.hasPrefix("-Xarch_") else { continue }
                    switch argument.value {
                    case "-nodefaultlibs", "-nostdlib": return false
                    case "-link-objc-runtime", "-no-link-objc-runtime": swift = argument.value == "-link-objc-runtime"
                    case "-fobjc-link-runtime": explicit = true
                    case "-fobjc-arc", "-fno-objc-arc": arc = argument.value == "-fobjc-arc"
                    default: continue
                    }
                }
                return swift || explicit || arc
            }
        }

        func recordedLinkInputs(in flags: [String]) -> Set<URL>? {
            guard let url = dependencyFile(in: flags), let data = try? Data(contentsOf: url) else { return nil }
            return try? NativePreviewBuildInputs.dependencyInfoInputs(data, relativeTo: linkerDirectory).files
        }

        private func dependencyFile(in flags: [String]) -> URL? {
            guard let index = flags.lastIndex(of: "-dependency_info"), flags.indices.contains(index + 1) else { return nil }
            return url(for: flags[index + 1])
        }

        // A completed link can outlive its temporary file list. Dependency
        // discovery only needs membership. Repeating a link still requires
        // the original inputs in order, including duplicates.
        func linkDependencies(includingAutolinks: Bool = false) throws -> (files: [URL], searchPaths: [(framework: Bool, url: URL)]) {
            var recoveredFromRecord = false
            let inputs = try linkedInputs(in: linkCommandLine) { path, flags in
                if let files = recordedLinkInputs(in: flags) {
                    recoveredFromRecord = true
                    return files.map(\.path)
                }
                guard let buildManifest, let file = url(for: path), let record = dependencyFile(in: flags) else { return nil }
                return NativePreviewBuildInputs.declaredLinkInputs(for: file, record: record, manifest: buildManifest)
            }
            // Objects can request libraries that appear only in ld's dependency record.
            if includingAutolinks, !recoveredFromRecord, let files = recordedLinkInputs(in: inputs.arguments.map(\.value)) {
                return (inputs.files + files.subtracting(inputs.files), inputs.searchPaths)
            }
            return (inputs.files, inputs.searchPaths)
        }

        static func imageSuffixes(in arguments: [String]) -> [String] {
            arguments.indices.dropFirst().compactMap { arguments[$0 - 1] == "-image_suffix" ? arguments[$0] : nil }
        }

        // ld checks explicit library options and positional archives for
        // suffixed siblings. It reads entries in a file list literally.
        static func imageVariant(of file: URL, libraryOption: Bool, suffixes: [String]) -> URL? {
            guard !suffixes.isEmpty, libraryOption || file.pathExtension == "a" else { return nil }
            let ext = file.pathExtension
            let stem = file.deletingPathExtension().lastPathComponent
            for suffix in suffixes {
                let name = stem + suffix + (ext.isEmpty ? "" : "." + ext)
                let candidate = file.deletingLastPathComponent().appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
            return nil
        }

        static func libraryFile(name: String, framework: Bool, in searchPaths: [(framework: Bool, url: URL)],
                                dylibsFirst: Bool, imageSuffixes: [String], sparseFrameworks: Bool, staticArchive: Bool = false) -> URL? {
            let paths = searchPaths.lazy.filter { $0.framework == framework }
            // ld tries the suffixes within each directory and library kind.
            // A plain dylib precedes a suffixed archive in the same directory.
            let variants = imageSuffixes + [""]
            let groups: [[String]]
            if framework {
                let base = String(name.prefix { $0 != "," })
                let root = "\(base).framework/\(base)"
                let version = "\(base).framework/Versions/Current/\(base)"
                func find(_ relativePath: String, suffix: String? = nil) -> URL? {
                    for path in paths {
                        let binary = path.url.appendingPathComponent(relativePath)
                        // ld follows the normal binary's symlink before appending
                        // a suffix supplied with -framework, even without sparse search.
                        let stem = suffix.map { binary.resolvingSymlinksInPath().path + $0 } ?? binary.path
                        for variant in variants {
                            let image = stem + variant
                            for file in [image + ".tbd", image] where FileManager.default.fileExists(atPath: file) {
                                return URL(filePath: file)
                            }
                        }
                    }
                    return nil
                }
                // An explicit suffix takes precedence across all -F directories.
                // With -image_suffix alone, ld tries the normal name in each one.
                if let comma = name.firstIndex(of: ",") {
                    let suffix = String(name[name.index(after: comma)...])
                    if let match = find(root, suffix: suffix) { return match }
                    if sparseFrameworks, let match = find(version, suffix: suffix) ?? find(version) { return match }
                    return find(root)
                }
                return find(root) ?? (sparseFrameworks ? find(version) : nil)
            } else if staticArchive {
                // libtool -static merges lib<name>.a even when a dylib or
                // text stub appears earlier in the library search path.
                groups = [["lib\(name).a"]]
            } else if name.hasSuffix(".o") {
                groups = [variants.map { String(name.dropLast(2)) + $0 + ".o" }]
            } else {
                let dynamic = variants.flatMap { ["lib\(name)\($0).tbd", "lib\(name)\($0).dylib"] }
                let archives = variants.map { "lib\(name)\($0).a" }
                groups = dylibsFirst ? [dynamic, archives] : [dynamic + archives]
            }
            let candidates = groups.lazy.flatMap { names in
                paths.flatMap { path in names.map { path.url.appendingPathComponent($0) } }
            }
            return candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
        }

        func linkedInputs(in rawCommand: [String]? = nil) throws -> LinkInputs {
            try linkedInputs(in: rawCommand ?? linkCommandLine) { _, _ in nil }
        }

        private func linkedInputs(in rawCommand: [String], recoverMembership: (String, [String]) -> [String]?) throws -> LinkInputs {
            let parsed = try linkArguments(in: rawCommand)
            let driverArguments = parsed.arguments
            // Darwin Clang inserts LIBRARY_PATH after driver -L and -Xarch
            // arguments and before the ordinary inputs forwarded to ld.
            var effective = driverArguments
            let driver = driverArguments.first.map { URL(filePath: $0.value).lastPathComponent }
            let usesClang = driver.map { !Self.linkTools.contains($0) } ?? false
            if !inheritedLibraryPaths.isEmpty, usesClang {
                let firstInput = driverArguments.dropFirst().firstIndex { $0.destination != .architectureLinker }
                let inherited = inheritedLibraryPaths.map { LinkArgument("-L" + $0, .linker) }
                effective.insert(contentsOf: inherited, at: firstInput ?? effective.endIndex)
            }
            let swift = NativePreviewBuildInputs.ResponseFileSyntax.driver(rawCommand) == .swiftDriver
            let arguments = Self.linkerOrder(effective, swift: swift).map { index in
                var argument = effective[index]
                argument.value = argument.linkerValue(swift: swift)
                // Clang uses the original spelling to select the source language,
                // but sends -ObjC to ld for both Objective-C and Objective-C++.
                if usesClang, argument.value == "-ObjC++", argument.destination == .driver || argument.destination == .clang {
                    argument.value = "-ObjC"
                }
                return argument
            }
            let command = arguments.map(\.value)
            var items: [LinkInput] = []
            let searchPaths = searchPaths(in: command).map { (framework: $0.argument != "-L", url: $0.url) }
            let searchMode = command.last { $0 == "-search_dylibs_first" || $0 == "-search_paths_first" }
            let suffixes = Self.imageSuffixes(in: command)
            let staticArchive = driver == "libtool" && command.contains("-static")
            let sparseFrameworks = command.contains("-search_in_sparse_frameworks")
            // Darwin Clang interprets -lstdc++ as a request for the selected
            // C++ runtime. Options sent straight to ld always name a library.
            func usesLibcXX(at index: Int) -> Bool {
                let destination = arguments[index].destination
                guard usesClang, destination == .driver || destination == .clang else { return false }
                var libcXX = true
                for option in arguments.dropFirst() where option.destination == .driver || option.destination == .clang {
                    if Self.noStandardLibraries.contains(option.value) { return false }
                    if option.value.hasPrefix("-stdlib=") { libcXX = option.value != "-stdlib=libstdc++" }
                }
                return libcXX
            }
            func library(_ option: String, _ name: String) -> LinkInput {
                let file = Self.libraryFile(name: name, framework: Self.frameworkOptions.contains(option),
                    in: searchPaths, dylibsFirst: searchMode == "-search_dylibs_first", imageSuffixes: suffixes,
                    sparseFrameworks: sparseFrameworks, staticArchive: staticArchive)
                return .library(LinkedLibrary(option: option, name: name, file: file))
            }
            func fileInput(_ file: URL, option: String? = nil) -> LinkInput {
                guard let variant = Self.imageVariant(of: file, libraryOption: option != nil, suffixes: suffixes) else {
                    return .file(file, option: option)
                }
                // Keep the original operand for replay so ld applies the suffix only once.
                return .file(variant, option: option, operand: file)
            }
            var index = 1
            while index < command.count {
                let argument = command[index]
                let next = command.indices.contains(index + 1) ? command[index + 1] : nil
                index += 1
                let operands = Self.nonInputOperandCount(for: argument)
                if Self.linkOutputOptions.contains(argument) {
                    index += 1
                } else if operands > 0 {
                    index += operands
                } else if argument == "-filelist", let next {
                    let entries = try fileListEntries(next) { recoverMembership(next, command) }
                    for entry in entries {
                        if let file = url(for: entry) {
                            let literal = Self.imageVariant(of: file, libraryOption: false, suffixes: suffixes) != nil
                            items.append(.file(file, option: literal ? "-filelist" : nil))
                        }
                    }
                    index += 1
                } else if Self.fileOptions.contains(argument), let next {
                    if let file = url(for: next) { items.append(fileInput(file, option: argument)) }
                    index += 1
                } else if Self.frameworkOptions.contains(argument), let next {
                    items.append(library(argument, next))
                    index += 1
                } else if let option = Self.libraryOption(for: argument) {
                    if let name = argument == option ? next : String(argument.dropFirst(option.count)) {
                        let translate = option == "-l" && name == "stdc++" && usesLibcXX(at: index - 1)
                        items.append(library(option, translate ? "c++" : name))
                        if argument == option { index += 1 }
                    }
                } else if let path = Self.responseFilePath(argument) {
                    // An unexpanded response file can hide entire objects and
                    // linker options, even when ld did not record the file itself.
                    guard let entries = recoverMembership(path, command) else {
                        throw NativePipelineRequired(reason: "The build did not retain the linker response file \(path) for \(buildableName).")
                    }
                    for entry in entries {
                        if let file = url(for: entry) { items.append(.file(file)) }
                    }
                } else if !argument.hasPrefix("-"), let file = url(for: argument, swiftSource: arguments[index - 1].isSwiftSource) {
                    items.append(fileInput(file))
                }
            }
            var seen: Set<URL> = []
            let files = items.compactMap(\.file).filter { seen.insert($0.resolvingSymlinksInPath()).inserted }
            return LinkInputs(files: files, searchPaths: searchPaths, items: items, arguments: arguments,
                              driverArguments: driverArguments, swiftCompilerArguments: parsed.swiftCompilerArguments)
        }

        // Driver arguments are literal paths. URL(filePath:) expands a
        // leading ~/ even when a different working directory was supplied.
        private func commandURL(_ path: String, relativeTo directory: URL?, hint: URL.DirectoryHint = .inferFromPath) -> URL {
            URL(filePath: path.hasPrefix("~/") ? "./" + path : path, directoryHint: hint, relativeTo: directory).absoluteURL
        }

        func expandedCommand(_ command: [String], in directory: URL?) throws -> [String] {
            try expand(command, syntax: .driver(command), in: directory)
        }

        private static func responseFilePath(_ argument: String) -> String? {
            // Install names such as @rpath/Foo are literal linker operands.
            guard argument.hasPrefix("@"), !argument.hasPrefix("@rpath/"),
                  !argument.hasPrefix("@loader_path/"), !argument.hasPrefix("@executable_path/") else { return nil }
            return String(argument.dropFirst())
        }

        private func expand(_ arguments: [String], syntax: NativePreviewBuildInputs.ResponseFileSyntax, in directory: URL?,
                            visiting: Set<URL> = [], track: (URL, Bool) -> Void = { _, _ in }) throws -> [String] {
            var expanded: [String] = []
            for argument in arguments {
                guard let operand = Self.responseFilePath(argument) else {
                    expanded.append(argument)
                    continue
                }
                let file = commandURL(operand, relativeTo: directory)
                let exists = FileManager.default.fileExists(atPath: file.path)
                track(file, exists)
                guard exists else {
                    expanded.append(argument)
                    continue
                }
                let path = file.resolvingSymlinksInPath()
                guard !visiting.contains(path) else {
                    throw NativeRuntimeError.invocation("Recursive response file: \(file.path)")
                }
                let nested = try NativePreviewBuildInputs.responseArguments(Data(contentsOf: file), syntax: syntax)
                expanded += try expand(nested, syntax: syntax, in: directory, visiting: visiting.union([path]), track: track)
            }
            return expanded
        }

        enum LinkDestination { case driver, compiler, clang, clangCompiler, linker, clangLinker, architectureLinker }

        struct LinkArgument {
            var value: String
            var destination: LinkDestination
            enum SwiftInput { case positional, afterSeparator }
            let swiftInput: SwiftInput?
            var isSwiftSource: Bool { swiftInput != nil && destination == .driver && value.hasSuffix(".swift") }

            // Swift forwards -Fsystem <path> as -F <path>. For Clang and
            // ld, -Fsystem already contains the relative path "system".
            func linkerValue(swift: Bool) -> String {
                swift && destination == .driver && swiftInput == nil && value == "-Fsystem" ? "-F" : value
            }

            init(_ value: String, _ destination: LinkDestination, swiftInput: SwiftInput? = nil) {
                self.value = value
                self.destination = destination
                self.swiftInput = swiftInput
            }
        }

        private func resolveSwiftSearchPaths(_ pathsAndFrameworks: inout [LinkArgument], relativeTo workingDirectory: URL) {
            // Swift resolves -F against its working directory, but sends
            // the original -L paths before the resolved library paths.
            var resolvedLibraries: [LinkArgument] = []
            var index = 0
            while index < pathsAndFrameworks.count {
                let flag = pathsAndFrameworks[index].value
                if flag == "-framework" { index += 2; continue }
                let separate = ["-F", "-Fsystem", "-L"].contains(flag)
                if separate { index += 1 }
                let path = separate ? pathsAndFrameworks[index].value : String(flag.dropFirst(2))
                if !path.hasPrefix("/") {
                    let resolved = commandURL(path, relativeTo: workingDirectory).path
                    if flag.hasPrefix("-L") { resolvedLibraries.append(.init("-L" + resolved, .driver)) }
                    else { pathsAndFrameworks[index].value = separate ? resolved : "-F" + resolved }
                }
                index += 1
            }
            pathsAndFrameworks += resolvedLibraries
        }

        private func linkArguments(in raw: [String]) throws
            -> (arguments: [LinkArgument], swiftDirectory: URL?, clangDirectory: URL?, swiftCompilerArguments: [String],
                configuration: NativePreviewBuildInputs.ClangConfiguration) {
            var configuration = NativePreviewBuildInputs.ClangConfiguration()
            var command = try expandedCommand(raw, in: driverDirectory)
            NativePreviewBuildInputs.isolateForwardedOutputs(in: &command)
            guard let executable = command.first else { return ([], nil, nil, [], configuration) }
            if Self.linkTools.contains(URL(filePath: executable).lastPathComponent) { return (command.map { LinkArgument($0, .driver) }, nil, nil, [], configuration) }
            func clangArguments(_ values: ArraySlice<String>, forwarded: Bool) throws
                -> (scoped: [LinkArgument], head: [LinkArgument], ordinary: [LinkArgument], workingDirectory: URL?) {
                let expanded = try configuration.expand(values, driver: command, directory: driverDirectory)
                let body = try clangLinkArguments(expanded.arguments, forwarded: forwarded)
                guard !expanded.head.isEmpty else { return (body.scoped, [], body.ordinary, body.workingDirectory) }
                let head = try clangLinkArguments(expanded.head[...], forwarded: forwarded)
                return (head.scoped + body.scoped, head.ordinary, body.ordinary, body.workingDirectory ?? head.workingDirectory)
            }
            let driver = LinkArgument(executable, .driver)
            guard NativePreviewBuildInputs.ResponseFileSyntax.driver(command) == .swiftDriver else {
                let clang = try clangArguments(command.dropFirst(), forwarded: false)
                return ([driver] + clang.scoped + clang.head + clang.ordinary, nil, clang.workingDirectory, [], configuration)
            }

            // Swift sends positional inputs to Clang first, then search paths,
            // frameworks, libraries, -Xlinker and -Xclang-linker.
            try NativePreviewBuildInputs.removeImporterOutputs(from: &command, directory: driverDirectory,
                                                              architecture: architecture, tracking: &configuration)
            var swift: [LinkArgument] = []
            var runtime: [LinkArgument] = []
            var stableSanitizerABI = false
            var pathsAndFrameworks: [LinkArgument] = []
            var libraries: [LinkArgument] = []
            var linker: [LinkArgument] = []
            var forwarded: [String] = []
            var scopedInputs: [LinkArgument] = []
            var workingDirectory: URL?
            var tailDirectory: URL?
            var skipFrontendOperand = false
            var arguments = command.dropFirst().makeIterator()
            func operand(for option: String) throws -> String {
                guard let value = arguments.next() else {
                    throw NativeRuntimeError.unsupportedContract("Missing argument for \(option) in \(buildableName).")
                }
                return value
            }
            parse: while let argument = arguments.next() {
                switch argument {
                case "-working-directory":
                    let path = try operand(for: argument)
                    workingDirectory = commandURL(path, relativeTo: driverDirectory, hint: .isDirectory)
                    swift += [.init(argument, .compiler), .init(path, .compiler)]
                case let flag where flag.hasPrefix("-working-directory="):
                    let path = String(flag.dropFirst("-working-directory=".count))
                    workingDirectory = commandURL(path, relativeTo: driverDirectory, hint: .isDirectory)
                    swift.append(.init(argument, .compiler))
                case "--":
                    // With a working directory Swift makes every input absolute
                    // before Clang can interpret a leading dash as an option.
                    if workingDirectory != nil {
                        swift += arguments.map { LinkArgument($0, .driver, swiftInput: .afterSeparator) }
                    } else {
                        let tail = try clangArguments(Array(arguments)[...], forwarded: false)
                        tailDirectory = tail.workingDirectory
                        scopedInputs = tail.scoped.map { LinkArgument($0.value, $0.destination, swiftInput: .afterSeparator) }
                        swift += (tail.head + tail.ordinary).map { LinkArgument($0.value, $0.destination, swiftInput: .afterSeparator) }
                    }
                    break parse
                case "-Xfrontend":
                    let value = try operand(for: argument)
                    if skipFrontendOperand { skipFrontendOperand = false }
                    else if let count = NativePreviewBuildInputs.swiftAuxiliaryOutputOperands(value) { skipFrontendOperand = count > 0 }
                    else { swift += [.init(argument, .compiler), .init(value, .compiler)] }
                case "-sanitize-stable-abi": stableSanitizerABI = true
                case "-Xlinker": linker.append(.init(try operand(for: argument), .linker))
                case "-Xclang-linker": forwarded.append(try operand(for: argument))
                case "-framework", "-F", "-Fsystem", "-L":
                    pathsAndFrameworks += [.init(argument, .driver), .init(try operand(for: argument), .driver)]
                case "-l": libraries += [.init(argument, .driver), .init(try operand(for: argument), .driver)]
                case "-o": swift += [.init(argument, .driver), .init(try operand(for: argument), .driver)]
                default:
                    if argument == "-link-objc-runtime" || argument == "-no-link-objc-runtime"
                        || argument == "-profile-generate" || argument.hasPrefix("-sanitize=") {
                        runtime.append(.init(argument, .driver))
                    } else if swiftLinkOptions.isLibrary(argument) {
                        libraries.append(.init(argument, .driver))
                    } else if argument.hasPrefix("-F") || argument.hasPrefix("-L") {
                        pathsAndFrameworks.append(.init(argument, .driver))
                    } else if argument == "-" || !argument.hasPrefix("-") {
                        swift.append(.init(argument, .driver, swiftInput: .positional))
                    } else if let count = NativePreviewBuildInputs.swiftAuxiliaryOutputOperands(argument) {
                        for _ in 0..<count { _ = try operand(for: argument) }
                    } else {
                        swift.append(.init(argument, .compiler))
                        let count = swiftLinkOptions.operands[argument] ?? (Self.driverOptions.contains(argument) ? 1 : 0)
                        for _ in 0..<count { swift.append(.init(try operand(for: argument), .compiler)) }
                    }
                }
            }
            if let workingDirectory {
                resolveSwiftSearchPaths(&pathsAndFrameworks, relativeTo: workingDirectory)
                for index in swift.indices where swift[index].destination == .driver {
                    let input = swift[index]
                    if input.value != "-", input.swiftInput == .afterSeparator || !input.value.hasPrefix("-") {
                        swift[index].value = commandURL(input.value, relativeTo: workingDirectory).path
                    }
                }
            }
            // Swift forwards this modifier only for its own sanitizer options,
            // before any overrides passed through -Xclang-linker.
            if stableSanitizerABI, runtime.contains(where: { $0.value.hasPrefix("-sanitize=") }) {
                runtime.append(.init("-sanitize-stable-abi", .driver))
            }
            let clang = try clangArguments(forwarded[...], forwarded: true)
            let inputs = [driver] + scopedInputs + clang.scoped + clang.head + swift
            // The final link runs separately. Keep autolink directives in
            // the objects instead of moving them to the driver's link job.
            let compiler = swift.filter { $0.destination == .compiler && $0.value != "-explicit-auto-linking" }
                + runtime + pathsAndFrameworks
            return (inputs + runtime + pathsAndFrameworks + libraries + linker + clang.ordinary,
                    workingDirectory, clang.workingDirectory ?? tailDirectory, compiler.map(\.value), configuration)
        }

        // The last -Xarch linker option can take the first ordinary linker
        // input as its operand. Both analysis and staging use that order.
        private func clangLinkArguments(_ command: ArraySlice<String>, forwarded: Bool, in directory: URL? = nil,
                                        track: (URL, Bool) -> Void = { _, _ in }) throws
            -> (scoped: [LinkArgument], ordinary: [LinkArgument], workingDirectory: URL?) {
            var workingDirectory: URL?
            var hasLinkerResponses = false
            let linker: LinkDestination = forwarded ? .clangLinker : .linker
            var priority: [LinkArgument] = []
            var result: [LinkArgument] = []
            var frontend = NativePreviewBuildInputs.ClangForwardedArguments()
            var preprocessor = NativePreviewBuildInputs.ClangForwardedArguments()
            var assembler = NativePreviewBuildInputs.ClangForwardedArguments()
            let compiler: LinkDestination = forwarded ? .clangCompiler : .compiler
            var arguments = command.makeIterator()
            while var argument = arguments.next() {
                // A selector applies to a single Clang argument, before
                // expanding -Wl into individual linker arguments.
                let selector = argument.hasPrefix("-Xarch_") ? argument : nil
                if let selector {
                    guard let operand = arguments.next() else {
                        throw NativeRuntimeError.unsupportedContract("Missing argument for \(selector) in \(buildableName).")
                    }
                    guard NativePreviewBuildInputs.clangSelector(selector, appliesTo: architecture) else { continue }
                    // Clang ignores a bare scoped input. For joined library
                    // options it forwards the value itself as a linker input.
                    guard operand.hasPrefix("-") else { continue }
                    // Clang translates -lstdc++ before expanding these selectors.
                    if let option = Self.libraryOption(for: operand),
                       let prefix = ["-l", "-weak-l", "-reexport-l"].first(where: option.hasPrefix) {
                        priority.append(.init(String(operand.dropFirst(prefix.count)), .architectureLinker))
                        continue
                    }
                    argument = operand
                }
                // Clang can remove these files even when only printing jobs.
                if let count = NativePreviewBuildInputs.clangAuxiliaryOutputOperands(argument) {
                    for _ in 0..<count { _ = arguments.next() }
                } else if argument.hasPrefix("-Wp,") {
                    if let flags = preprocessor.preprocessorOptions(argument) { result.append(.init(flags, compiler)) }
                } else if argument.hasPrefix("-Wa,") || argument == "-Xassembler" {
                    // The standalone assembler accepts driver output options. A path
                    // can arrive through a different forwarding flag than its option.
                    if argument == "-Xassembler" {
                        guard let operand = arguments.next() else {
                            throw NativeRuntimeError.unsupportedContract("Missing argument for \(argument) in \(buildableName).")
                        }
                        if assembler.keep(operand) { result += [.init(argument, compiler), .init(operand, compiler)] }
                    } else {
                        let values = argument.dropFirst(4).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                        let kept = try expand(values, syntax: .llvmGNU, in: driverDirectory).filter { assembler.keep($0) }
                        // The integrated assembler binds -defsym to its value within
                        // one -Wa list. A response file can also contain literal commas.
                        if kept.contains(where: { $0.contains(",") }) {
                            for value in kept { result += [.init("-Xassembler", compiler), .init(value, compiler)] }
                        } else if !kept.isEmpty {
                            result.append(.init("-Wa," + kept.joined(separator: ","), compiler))
                        }
                    }
                } else if argument == "-Xpreprocessor" || argument == "-Xclang" || argument.hasPrefix("-Xclang=") {
                    guard let operand = argument.hasPrefix("-Xclang=") ? String(argument.dropFirst("-Xclang=".count)) : arguments.next() else {
                        throw NativeRuntimeError.unsupportedContract("Missing argument for \(argument) in \(buildableName).")
                    }
                    let option = argument == "-Xpreprocessor" ? argument : "-Xclang"
                    if option == "-Xpreprocessor" ? preprocessor.keep(operand) : frontend.keep(operand) {
                        result += [.init(option, compiler), .init(operand, compiler)]
                    }
                } else if argument.hasPrefix("-u"),
                          !["-undef", "-undefined", "-unexported_symbols_list", "-umbrella"].contains(argument),
                          !argument.hasPrefix("-unwindlib=") {
                    guard let symbol = argument == "-u" ? arguments.next() : String(argument.dropFirst(2)) else {
                        throw NativeRuntimeError.unsupportedContract("Missing argument for -u in \(buildableName).")
                    }
                    // Clang moves both spellings before the forwarded linker inputs.
                    let driver: LinkDestination = forwarded ? .clang : .driver
                    result += [.init("-u", driver), .init(symbol, driver)]
                } else if Self.clangCompilerOptions.contains(argument) || Self.driverOptions.contains(argument) {
                    guard let operand = arguments.next() else {
                        throw NativeRuntimeError.unsupportedContract("Missing argument for \(argument) in \(buildableName).")
                    }
                    if argument == "-working-directory" {
                        workingDirectory = commandURL(operand, relativeTo: directory ?? driverDirectory, hint: .isDirectory)
                    }
                    // Clang's -x takes a language, while ld's -x has no operand.
                    result += [.init(argument, compiler), .init(operand, compiler)]
                } else if argument.hasPrefix("-working-directory=") {
                    let path = String(argument.dropFirst("-working-directory=".count))
                    workingDirectory = commandURL(path, relativeTo: directory ?? driverDirectory, hint: .isDirectory)
                    result.append(.init(argument, compiler))
                } else if argument == "-Xlinker" {
                    guard let operand = arguments.next() else {
                        throw NativeRuntimeError.unsupportedContract("Missing argument for \(argument) in \(buildableName).")
                    }
                    result.append(.init(operand, linker))
                } else if argument.hasPrefix("-Wl,") {
                    let values = argument.dropFirst(4).split(separator: ",", omittingEmptySubsequences: false)
                    if argument.contains(",@") { hasLinkerResponses = true }
                    if selector != nil { priority += values.map { LinkArgument(String($0), .architectureLinker) } }
                    else { result += values.map { LinkArgument(String($0), linker) } }
                } else {
                    if let selector {
                        // Clang accepts unknown scoped options without passing them to ld.
                        // In particular, a scoped -map cannot consume the next argument.
                        result.append(.init(selector, compiler))
                        if !Self.scopedLinkOption(argument) {
                            result.append(.init(argument, compiler))
                            continue
                        }
                    }
                    result.append(.init(argument, forwarded ? .clang : .driver))
                }
            }
            // Clang changes the working directory for the whole link, including
            // response files that precede the option. Ignore unselected architectures.
            if hasLinkerResponses {
                let base = workingDirectory ?? directory ?? linkerDirectory
                func expandResponses(_ arguments: [LinkArgument]) throws -> [LinkArgument] {
                    try arguments.flatMap { argument -> [LinkArgument] in
                        guard argument.destination == linker || argument.destination == .architectureLinker,
                              Self.responseFilePath(argument.value) != nil else { return [argument] }
                        return try expand([argument.value], syntax: .llvmGNU, in: base, track: track)
                            .map { LinkArgument($0, argument.destination) }
                    }
                }
                priority = try expandResponses(priority)
                result = try expandResponses(result)
            }
            return (priority, result, workingDirectory)
        }

        // A C object can require a profiling or sanitizer runtime even if
        // instrumentation is disabled for the selected Swift file.
        static func isClangRuntimeOption(_ flag: String) -> Bool {
            guard flag.hasPrefix("-") else { return false }
            switch flag.prefix(while: { $0 != "=" }) {
            case "-fsanitize", "-fno-sanitize", "-fsanitize-coverage", "-fno-sanitize-coverage",
                 "-fsanitize-trap", "-fno-sanitize-trap", "-fsanitize-undefined-trap-on-error", "-fno-sanitize-undefined-trap-on-error",
                 "-fsanitize-link-runtime", "-fno-sanitize-link-runtime", "-fsanitize-minimal-runtime", "-fno-sanitize-minimal-runtime",
                 "-fsanitize-stable-abi", "-fno-sanitize-stable-abi", "-fsanitize-stats", "-fno-sanitize-stats",
                 "-shared-libsan", "-static-libsan", "-shared-libasan", "-static-libasan",
                 "-coverage", "--coverage", "-fprofile-arcs", "-fno-profile-arcs", "-fcreate-profile",
                 "-fprofile-instr-generate", "-fno-profile-instr-generate", "-fprofile-generate", "-fno-profile-generate",
                 "-fcs-profile-generate", "-fprofile-generate-cold-function-coverage":
                return true
            default: return false
            }
        }

        private static func scopedLinkOption(_ argument: String) -> Bool {
            argument.hasPrefix("-F") || argument.hasPrefix("-L") || argument.hasPrefix("-stdlib=")
                || isClangRuntimeOption(argument)
                || ["-all_load", "-dead_strip", "-flat_namespace", "-force_flat_namespace", "-twolevel_namespace",
                    "-rdynamic", "-headerpad_max_install_names"].contains(argument)
        }

        // These Darwin driver options reach ld before positional inputs.
        // The same spelling inside -Wl or -Xlinker stays at the input site.
        private static let earlyLinkOptions: Set<String> = [
            "-u", "-force_load", "-undefined", "-ObjC", "-ObjC++", "-all_load", "-dead_strip", "-dead_strip_dylibs",
            "-flat_namespace", "-force_flat_namespace", "-twolevel_namespace", "-headerpad_max_install_names",
            "-rdynamic", "-init", "-sectalign", "-client_name", "-exported_symbols_list", "-unexported_symbols_list",
            "-sectcreate", "-allowable_client", "-umbrella", "-sub_umbrella", "-sub_library", "-weak_reference_mismatches",
            "-read_only_relocs", "-multiply_defined", "-dylinker_install_name", "-seg_addr_table", "-dylib_file",
            "-sectorder", "-segprot", "-segaddr", "-why_load", "-twolevel_namespace_hints", "-no_dead_strip_inits_and_terms",
            "-s", "-t", "-w", "-X", "-bundle_loader", "-bundle", "-bind_at_load", "-private_bundle", "-prebind",
        ]

        static func linkerOrder(_ command: [LinkArgument], swift: Bool) -> [Int] {
            guard let driver = command.first, !linkTools.contains(URL(filePath: driver.value).lastPathComponent) else { return Array(command.indices) }
            enum Group { case early, paths, inputs, frameworks, omitted }
            var groups: [Group: [Int]] = [:]
            var operands: [LinkDestination: (Group, Int)] = [:]
            for index in command.indices.dropFirst() {
                let argument = command[index]
                let group: Group
                let count: Int
                switch argument.destination {
                case .compiler, .clangCompiler: continue
                case .linker, .clangLinker, .architectureLinker:
                    group = .inputs
                    count = 0
                case .driver, .clang:
                    if let (owner, remaining) = operands.removeValue(forKey: argument.destination) {
                        group = owner
                        count = remaining - 1
                    } else if driverOptions.contains(argument.value) || argument.value == "-o" {
                        group = .omitted
                        count = 1
                    } else if earlyLinkOptions.contains(argument.value) {
                        group = .early
                        count = fileOptions.contains(argument.value) ? 1 : nonInputOperandCount(for: argument.value)
                    } else if argument.value.hasPrefix("-L") {
                        group = .paths
                        count = argument.value == "-L" ? 1 : 0
                    } else if argument.value.hasPrefix("-F") {
                        // Darwin Clang puts driver framework paths after the
                        // framework inputs forwarded directly to ld.
                        group = .frameworks
                        count = argument.linkerValue(swift: swift) == "-F" ? 1 : 0
                    } else {
                        group = .inputs
                        count = 0
                    }
                }
                if count > 0 { operands[argument.destination] = (group, count) }
                if group != .omitted { groups[group, default: []].append(index) }
            }
            return [command.startIndex] + [Group.early, .paths, .inputs, .frameworks].flatMap { groups[$0] ?? [] }
        }

        var compilerSearchPaths: [(argument: String, url: URL)] {
            get throws { try compilerSearchPaths(in: compilerCommand.arguments, relativeTo: compilerCommand.workingDirectory) }
        }

        func searchPaths(in command: [String]) -> [(argument: String, url: URL)] {
            searchPaths(in: command, relativeTo: linkerDirectory)
        }

        private func searchPaths(in arguments: [String], relativeTo directory: URL?, swift: Bool = false) -> [(argument: String, url: URL)] {
            searchPathOptions(in: arguments, swift: swift).compactMap { option, path in
                guard directory != nil || path.hasPrefix("/") else { return nil }
                return (option, commandURL(path, relativeTo: directory))
            }
        }

        private func searchPathOptions(in arguments: [String], swift: Bool) -> [(argument: String, path: String)] {
            var paths: [(argument: String, path: String)] = []
            var systemFrameworks: [(argument: String, path: String)] = []
            var options = arguments.makeIterator()
            while let argument = options.next() {
                let system = swift && argument == "-Fsystem"
                guard !argument.hasPrefix("-iframeworkwithsysroot"),
                      let option = system ? "-Fsystem" : ["-F", "-L", "-iframework"].first(where: { argument.hasPrefix($0) }) else { continue }
                let path: String
                if argument == option {
                    guard let value = options.next() else { continue }
                    path = value
                } else { path = String(argument.dropFirst(option.count)) }
                // Clang passes -iframework paths after all regular -F paths to ld.
                if option == "-iframework" { systemFrameworks.append(("-Fsystem", path)) }
                else { paths.append((option, path)) }
            }
            return paths + systemFrameworks
        }

        func compilerSearchPaths(in command: [String], relativeTo directory: URL?,
                                 track: (URL, Bool) -> Void = { _, _ in }) throws -> [(argument: String, url: URL)] {
            let importer = NativePreviewBuildInputs.importerArguments(in: command)
            var driver: [String] = []
            var frontend: [String] = []
            var linker: [LinkArgument] = []
            var clangLinker: [String] = []
            var workingDirectory = directory
            var options = command.indices.lazy.filter { !importer.positions.contains($0) }.makeIterator()
            while let index = options.next() {
                switch command[index] {
                case "-Xfrontend":
                    if let value = options.next() { frontend.append(command[value]) }
                case "-Xlinker":
                    if let value = options.next() { linker.append(.init(command[value], .linker)) }
                case "-Xclang-linker":
                    if let value = options.next() { clangLinker.append(command[value]) }
                case "-Xllvm":
                    _ = options.next()
                case "-working-directory":
                    if let value = options.next() {
                        workingDirectory = commandURL(command[value], relativeTo: directory, hint: .isDirectory)
                    }
                case let option where option.hasPrefix("-working-directory="):
                    workingDirectory = commandURL(String(option.dropFirst("-working-directory=".count)),
                        relativeTo: directory, hint: .isDirectory)
                default:
                    driver.append(command[index])
                }
            }
            var selector: String?
            let selected = importer.arguments.compactMap { item -> String? in
                let argument = command[item.index]
                if let scope = selector {
                    selector = nil
                    return NativePreviewBuildInputs.clangSelector(scope, appliesTo: architecture) ? argument : nil
                }
                guard argument.hasPrefix("-Xarch_") else { return argument }
                selector = argument
                return nil
            }
            let paths = searchPaths(in: frontend, relativeTo: directory, swift: true)
                + searchPaths(in: selected, relativeTo: workingDirectory)
            if linker.isEmpty, clangLinker.isEmpty, workingDirectory == directory {
                return searchPaths(in: driver, relativeTo: directory, swift: true) + paths
            }

            // Keep the original driver and ld destinations until Darwin's link
            // order is known, including -Xlinker and -Wl forwarded through Clang.
            let clang = try clangLinkArguments(clangLinker[...], forwarded: true, in: directory, track: track)
            var driverPaths = searchPathOptions(in: driver, swift: true).flatMap { option, path in
                [LinkArgument(option, .driver), LinkArgument(path, .driver)]
            }
            if let workingDirectory, workingDirectory != (clang.workingDirectory ?? directory) {
                resolveSwiftSearchPaths(&driverPaths, relativeTo: workingDirectory)
            }
            var arguments = [LinkArgument("swiftc", .driver)] + clang.scoped + driverPaths
            for (option, url) in paths {
                arguments += [.init(option, .driver), .init(url.path, .driver)]
            }
            arguments += linker + clang.ordinary
            let ordered = Self.linkerOrder(arguments, swift: true).dropFirst().map { arguments[$0].linkerValue(swift: true) }
            return searchPaths(in: ordered, relativeTo: clang.workingDirectory ?? directory)
        }

        var driverDirectory: URL? { linkerWorkingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) } }
        var linkerDirectory: URL? { clangWorkingDirectory ?? driverDirectory }

        func url(for path: String, swiftSource: Bool = false) -> URL? {
            if path.hasPrefix("/") { return URL(filePath: path) }
            guard let directory = swiftSource ? driverDirectory : linkerDirectory else { return nil }
            return commandURL(path, relativeTo: directory)
        }
    }

    private let runtime = ABIRuntime.shared
    private let installation: NativeXcodeInstallation
    private var cachedSwiftLinkOptions: SwiftLinkOptions?
    private var clients: [UUID: Cancellation] = [:]
    private var performMethod: NativeSwiftMethod<@concurrent (AnyObject, AnyObject) async throws -> AnyObject>?

    init(installation: NativeXcodeInstallation) {
        self.installation = installation
    }

    // SwiftPM in IDEKit and the toolchain's driver ship separate copies of
    // TSCBasic. Read the options in a child before loading IDEKit there.
    private func swiftLinkOptions() async throws -> SwiftLinkOptions {
        if let cachedSwiftLinkOptions { return cachedSwiftLinkOptions }
        guard let executable = Bundle.main.executableURL else {
            throw NativePipelineRequired(reason: "Cannot find the native host executable to load Swift driver options.")
        }
        let options = try await SwiftLinkOptions.load(using: executable, installation: installation)
        cachedSwiftLinkOptions = options
        return options
    }

    func prepare(workspace: AnyObject) async throws -> NativeSwiftMethod<@concurrent (AnyObject, AnyObject) async throws -> AnyObject> {
        if let performMethod { return performMethod }
        let bound = try await runtime.object(workspace).resolve(
            .swift(
                .method(
                    "(extension in PreviewsIDEAPI):__C.IDEWorkspace.performTask(on: __C.IDEScheme, for: __C.IDESchemeOperationParameters) async throws -> __C.DVTOperation",
                    as: (@concurrent (AnyObject, AnyObject) async throws -> AnyObject).self)))
        performMethod = bound.method
        return bound.method
    }

    func runnableBuildable(in scheme: AnyObject) throws -> AnyObject? {
        guard let action = try NativeObjCGetters.object(scheme, selector: "launchSchemeAction"),
              let runnable = try NativeObjCGetters.object(action, selector: "runnable") else { return nil }
        return try NativeObjCGetters.object(runnable, selector: "buildableProduct")
    }

    static func isRunnable(_ buildable: NSObject, runnable: AnyObject?) -> Bool {
        guard let runnable else { return false }
        return buildable.isEqual(runnable)
    }

    private struct SchemeBuild {
        let scheme: AnyObject
        let runnable: AnyObject?
        let buildables: NativeSwiftValue
        let operation: AnyObject
        let descriptions: NativeSwiftValue
        let startedAt: Date
        let completedAt: Date
    }

    private func buildScheme(workspace: AnyObject, destination: AnyObject, image: URL) async throws -> SchemeBuild {
        try Task.checkCancellation()
        let buildSystem = try await runtime.resolve(.swift(.type("PreviewsIDEAPI.BuildSystem")), in: .path(image))
        let buildables = try await buildSystem.resolve(
            .swift(
                .staticMethod(
                    "buildables(scheme: __C.IDEScheme, workspace: __C.IDEWorkspace, runContextManager: __C.IDERunContextManager, executionEnvironment: __C.IDEExecutionEnvironment) -> [__C.IDEBuildable]",
                    as: ((AnyObject, AnyObject, AnyObject, AnyObject) -> NativeSwiftValue).self)))
        let clientType = try await runtime.resolve(.swift(.type("PreviewsIDEAPI.BuildOperationClient")), in: .path(image))
        let initialize = try await clientType.resolve(.swift(.initializer("init() -> PreviewsIDEAPI.BuildOperationClient", as: (() -> AnyObject).self)))
        let client = try unsafe initialize.unsafeInvoke()
        let cancel = try await runtime.object(client).resolve(.swift(.method("cancelBuildOperation() -> ()", as: (() -> Void).self)))
        let cancellation = Cancellation(cancel: { try unsafe cancel.unsafeInvoke() })
        let identifier = UUID()
        clients[identifier] = cancellation
        defer { clients[identifier] = nil }

        let perform = try await prepare(workspace: workspace)
        try Task.checkCancellation()
        // Match BuildSystem.buildScheme: capture the selection before the task can update the model.
        guard let manager = try NativeObjCGetters.object(workspace, selector: "runContextManager"),
              let scheme = try NativeObjCGetters.object(manager, selector: "activeRunContext"),
              let environment = try NativeObjCGetters.object(workspace, selector: "executionEnvironment") else {
            throw NativeRuntimeError.invalidRequest("The workspace has no active scheme, run destination, or execution environment")
        }
        let runnable = try runnableBuildable(in: scheme)
        let selectedBuildables = try unsafe buildables.unsafeInvoke(scheme, workspace, manager, environment)
        let parameters = try operationParameters(environment: environment, destination: destination, client: client)
        let buildStartedAt = Date()
        let operation: AnyObject = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try unsafe await perform.unsafeInvoke(on: workspace, scheme, parameters)
        } onCancel: {
            Task { @MainActor in cancellation.cancel() }
        }
        let buildCompletedAt = Date()
        try Task.checkCancellation()
        try cancellation.checkFailure()
        let operations = try buildOperations(in: operation)
        guard let priorBuild = operations.last else {
            throw NativeRuntimeError.invocation("The native scheme task returned no IDEBuildOperation")
        }
        try checkBuildResults(operations)
        let descriptions = try await targetDescriptions(for: selectedBuildables, workspace: workspace, priorBuild: priorBuild, image: image)
        try Task.checkCancellation()
        return SchemeBuild(scheme: scheme, runnable: runnable, buildables: selectedBuildables, operation: priorBuild,
            descriptions: descriptions, startedAt: buildStartedAt, completedAt: buildCompletedAt)
    }

    static func snippetTargetIndex(in targets: [Target], source: URL, platform: NativePreviewPlatform,
                                   architecture: String?) throws -> Int {
        let file = source.resolvingSymlinksInPath()
        let matches = targets.indices.filter { index in
            let target = targets[index]
            return NativePreviewPlatform(sdkRoot: target.sdkRoot, sdkVariant: target.sdkVariant) == platform
                && target.sourceFiles.contains { $0.resolvingSymlinksInPath() == file }
        }
        guard !matches.isEmpty else {
            throw NativePipelineRequired(reason: "Xcode did not provide per-file build information for \(source.lastPathComponent). Select an unoptimized scheme that builds this file.")
        }
        let runnable = matches.filter { targets[$0].isRunnable }
        let candidates = runnable.isEmpty ? matches : runnable
        // A universal build describes the same source once per architecture.
        // A single translated Mac target can still run without an arm64 slice.
        if candidates.count == 1, let index = candidates.first { return index }
        let preferred = candidates.filter { targets[$0].architecture == (architecture ?? "arm64") }
        guard preferred.count == 1, let index = preferred.first else {
            throw NativePipelineRequired(reason: "Select a scheme that builds the file in a single target for this destination.")
        }
        return index
    }

    func snippetSelection(workspace: AnyObject, destination: AnyObject, platform: NativePreviewPlatform,
                          source: URL) async throws -> NativePreviewStaging.Selection {
        let image = installation.framework("PreviewsIDEAPI", in: "PlugIns")
        let build = try await buildScheme(workspace: workspace, destination: destination, image: image)
        let records = try await targetRecords(build.descriptions, image: image, runnable: build.runnable,
            workspace: workspace, priorBuild: build.operation)
        let targets = records.map(\.target)
        let index = try Self.snippetTargetIndex(in: targets, source: source, platform: platform,
            architecture: NativeObjCGetters.optionalString(destination, selector: "targetArchitecture"))
        let record = records[index]
        var target = record.target
        target.compilerCommand = try await compilerCommand(for: record, priorBuild: build.operation,
            workspace: workspace, source: source, image: image)
        var consumer: NativePreviewStaging.Selection?
        var dependencyRecords = records.filter {
            $0.target.architecture == target.architecture && $0.target.sdkRoot == target.sdkRoot && $0.target.sdkVariant == target.sdkVariant
        }
        // Apps carry their package resources inside the bundle. Executables and
        // libraries can instead have resource products alongside the linked image.
        if let output = target.outputURL, NativePreviewStaging.productBundle(containing: output) == nil {
            let graph = try await dependencies(for: record, records: records, buildables: build.buildables, image: image,
                priorBuild: build.operation, workspace: workspace, scheme: build.scheme, destination: destination, forSnippet: true)
            target.resourceURLs = graph.resources
            // The consuming app can link peers outside the selected library's
            // dependency graph. Retain their per-architecture build settings.
            let known = Set(graph.records.compactMap { $0.target.outputURL?.resolvingSymlinksInPath() })
            dependencyRecords = graph.records + dependencyRecords.filter { record in
                record.target.outputURL.map { !known.contains($0.resolvingSymlinksInPath()) } == true
            }
            if try NativePreviewBinary.isStaticLibrary(at: output, architecture: target.architecture) {
                target.dependencies = graph.linkDependencies
                consumer = try NativePreviewStaging.selectTarget(targets, source: source, platform: platform,
                    architecture: target.architecture, forSnippet: true)
            }
        }
        // The selected file needs Xcode's preview command. A linked archive
        // only needs the search paths from its original build settings.
        let priorBuild = build.operation
        return .init(source: target, host: consumer?.host ?? target, intermediates: consumer?.intermediates ?? [],
                     dependencyTargets: dependencyRecords.map(\.target), buildStartedAt: build.startedAt) { [self, dependencyRecords] peer in
            guard peer.sourceFiles.contains(where: { $0.pathExtension == "swift" }),
                  let record = dependencyRecords.first(where: { $0.target.outputURL == peer.outputURL }) else {
                return try peer.compilerSearchPaths
            }
            let command = try await compilerCommand(for: record, priorBuild: priorBuild, workspace: workspace, image: image)
            return try peer.compilerSearchPaths(in: command.arguments, relativeTo: command.workingDirectory)
        }
    }

    func build(workspace: AnyObject, destination selection: NativePreviewDestinations.Selection, source: URL) async throws -> Result {
        let info = selection.selected
        let image = installation.framework("PreviewsIDEAPI", in: "PlugIns")
        let workspaceBuilder = try? selection.workspaceBuilder()
        let build = try await buildScheme(workspace: workspace, destination: info.value, image: image)
        let records = try await targets(build.descriptions, buildables: build.buildables, image: image,
            runnable: build.runnable, priorBuild: build.operation, workspace: workspace, source: source,
            platform: info.previewPlatform, scheme: build.scheme, destination: info.value)
        var result = Result(targets: records.targets, previewRoots: records.previewRoots, destinationIdentifier: info.identifier,
                      previewDestinationIdentifier: info.previewIdentifier,
                      platformIdentifier: info.platformIdentifier, previewPlatform: info.previewPlatform,
                      platformName: info.platformName, deviceModelName: info.deviceModelName, systemVersion: info.systemVersion)
        result.buildStartedAt = build.startedAt
        result.buildCompletedAt = build.completedAt
        result.workspaceBuilder = workspaceBuilder
        do {
            var compilerCommands: [NativePreviewBuildInputs.CompilerCommand] = []
            var configuration = NativePreviewBuildInputs.ClangConfiguration()
            var pendingInputs = result.targets + result.previewRoots
            while let target = pendingInputs.popLast() {
                let command = target.compilerCommand
                if !command.arguments.isEmpty { compilerCommands.append(command) }
                // A response file can change the staged link without changing
                // the archive. Track only the files the current architecture uses.
                if command.arguments.contains(where: { $0.hasPrefix("-Wl,") && $0.contains(",@") }) {
                    _ = try target.compilerSearchPaths(in: command.arguments, relativeTo: command.workingDirectory) { file, exists in
                        if exists { result.inputProducts.insert(file) }
                        else { configuration.missing.insert(file) }
                    }
                }
                configuration.files.formUnion(target.linkConfiguration.files)
                configuration.missing.formUnion(target.linkConfiguration.missing)
                pendingInputs += target.dependencies
            }
            if let inputs = try await declaredInputs(for: build.buildables, workspace: workspace, priorBuild: build.operation,
                compilerCommands: compilerCommands) {
                result.declaredInputFiles = inputs.files.union(configuration.files)
                result.missingInputFiles = inputs.missing.union(configuration.missing)
                result.inputProducts.formUnion(inputs.products)
                result.generatedInputPaths = inputs.generated
                result.generatedInputFiles = inputs.generatedFiles
                result.generatedMissingInputFiles = inputs.generatedMissingFiles
                result.generatedInputExclusions = inputs.discovery
                result.inputCaptureExclusions = inputs.exclusions
            }
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
        }
        return result
    }

    func cancelPendingOperations() {
        for client in Array(clients.values) { client.cancel() }
    }

    private func operationParameters(environment: AnyObject, destination: AnyObject, client: AnyObject) throws -> AnyObject {
        guard let commandClass = NSClassFromString("IDESchemeCommand"),
              let parametersClass = NSClassFromString("IDESchemeOperationParameters") else {
            throw NativeRuntimeError.unavailable("Xcode scheme operation classes are unavailable")
        }
        let command = try runtime.object(commandClass as AnyObject).resolveAndWait(.objc(.method("launchSchemeCommand", as: (() -> AnyObject).self)))
        let factory = try runtime.object(parametersClass as AnyObject).resolveAndWait(
            .objc(
                .method(
                    "operationParametersWithSchemeTask:buildCommand:executionEnvironment:runDestination:schemeCommand:commandName:invocationRecord:",
                    as: ((Int64, Int64, AnyObject, AnyObject, AnyObject, String, AnyObject?) -> AnyObject).self)))
        // BuildSystem.buildScheme uses these native scheme-task/build-command
        // values. Performing the task directly does not launch a preview agent.
        let parameters = try unsafe factory.unsafeInvoke(2, 8, environment, destination, command.unsafeInvoke(), "Build", nil)
        let setClient = try runtime.object(parameters).resolveAndWait(.objc(.method("setBuildOperationClientInfo:", as: ((AnyObject) -> Void).self)))
        try unsafe setClient.unsafeInvoke(client)
        return parameters
    }

    private func buildOperations(in operation: AnyObject) throws -> [AnyObject] {
        guard let buildClass = NSClassFromString("IDEBuildOperation"),
              let groupClass = NSClassFromString("DVTOperationGroup"),
              let object = operation as? NSObject else {
            throw NativeRuntimeError.unsupportedContract("The native scheme task returned an unsupported operation")
        }
        if object.isKind(of: buildClass) { return [operation] }
        guard object.isKind(of: groupClass) else { return [] }
        let suboperations = try runtime.object(operation).resolveAndWait(.objc(.method("suboperations", as: (() -> NSArray).self)))
        return try unsafe suboperations.unsafeInvoke().flatMap { try buildOperations(in: $0 as AnyObject) }
    }

    private func checkBuildResults(_ operations: [AnyObject]) throws {
        for operation in operations {
            let result = try runtime.object(operation).resolveAndWait(.objc(.method("result", as: (() -> Int).self)))
            let value = try unsafe result.unsafeInvoke()
            // performTask finishes the operation without throwing compiler failures.
            // Xcode's BuildOperationErrorDetector treats native result 1 as success.
            guard value == 1 else {
                let messages = try NativeObjCGetters.object(operation, selector: "buildLog").map { try buildErrors(in: $0) } ?? []
                let details = messages.joined(separator: "\n")
                throw NativeRuntimeError.invocation(details.isEmpty
                    ? "The native build failed with result \(value)"
                    : "The native build failed with result \(value):\n\(details)")
            }
        }
    }

    private func buildErrors(in section: AnyObject) throws -> [String] {
        if let text = try NativeObjCGetters.optionalString(section, selector: "text") {
            let errors = try runtime.object(section).resolveAndWait(.objc(.method("totalNumberOfErrors", as: (() -> UInt).self)))
            let failures = try runtime.object(section).resolveAndWait(.objc(.method("totalNumberOfTestFailures", as: (() -> UInt).self)))
            guard try unsafe errors.unsafeInvoke() > 0 || failures.unsafeInvoke() > 0 else { return [] }
            let title = try NativeObjCGetters.optionalString(section, selector: "title")
            return [title.map { "\($0)\n\(text)" } ?? text]
        }
        let subsections = try runtime.object(section).resolveAndWait(.objc(.method("subsections", as: (() -> NSArray).self)))
        return try unsafe subsections.unsafeInvoke().flatMap { try buildErrors(in: $0 as AnyObject) }
    }

    private func targetDescriptions(for buildables: NativeSwiftValue, workspace: AnyObject, priorBuild: AnyObject,
                                    image: URL) async throws -> NativeSwiftValue {
        let buildSystem = try await runtime.resolve(.swift(.type("PreviewsIDEAPI.BuildSystem")), in: .path(image))
        let describe = try await buildSystem.resolve(
            .swift(
                .staticMethod(
                    "builtTargetDescriptions(workspace: __C.IDEWorkspace, priorBuild: __C.IDEBuildOperation, buildables: [__C.IDEBuildable]) async throws -> [(__C.IDEBuildable, [PreviewsIDEAPI.IDEBuiltTargetDescription])]",
                    as: (@concurrent (AnyObject, AnyObject, NativeSwiftValue) async throws -> NativeSwiftValue).self)))
        return try unsafe await describe.unsafeInvoke(workspace, priorBuild, buildables)
    }

    private typealias TargetRecord = (buildable: NSObject, native: Any, target: Target)

    private func targets(_ descriptions: NativeSwiftValue, buildables: NativeSwiftValue, image: URL, runnable: AnyObject?, priorBuild: AnyObject,
                         workspace: AnyObject, source: URL, platform: NativePreviewPlatform?,
                         scheme: AnyObject, destination: AnyObject) async throws -> (targets: [Target], previewRoots: [Target]) {
        let records = try await targetRecords(descriptions, image: image, runnable: runnable,
            workspace: workspace, priorBuild: priorBuild)
        var result = records.map(\.target)
        var previewRoots: [Target] = []
        if let platform {
            let selection = try NativePreviewStaging.selectTarget(result, source: source, platform: platform)
            if let index = result.firstIndex(where: {
                $0.outputURL == selection.host.outputURL && $0.sdkRoot == selection.host.sdkRoot
                    && $0.sdkVariant == selection.host.sdkVariant && $0.architecture == selection.host.architecture
            }) {
                result[index].rendererEnvironment = try sanitizerEnvironment(for: records[index].buildable, priorBuild: priorBuild,
                    scheme: scheme, destination: destination)
            }
            if let output = selection.source.outputURL,
               let index = result.firstIndex(where: {
                   $0.outputURL == output && $0.sdkRoot == selection.source.sdkRoot
                       && $0.sdkVariant == selection.source.sdkVariant && $0.architecture == selection.source.architecture
               }) {
                if try NativePreviewBinary.isStaticLibrary(at: output) {
                    result[index].compilerCommand = try await compilerCommand(for: records[index], priorBuild: priorBuild,
                        workspace: workspace, image: image)
                }
                if let hostOutput = selection.host.outputURL, NativePreviewStaging.productBundle(containing: hostOutput) == nil {
                    let sourceRecord = (buildable: records[index].buildable, native: records[index].native, target: result[index])
                    let dependencies = try await dependencies(for: sourceRecord, records: records, buildables: buildables, image: image,
                        priorBuild: priorBuild, workspace: workspace, scheme: scheme, destination: destination)
                    previewRoots = dependencies.roots
                    result[index].dependencies = dependencies.linkDependencies
                    result[index].resourceURLs = dependencies.resources
                    for record in dependencies.records {
                        let dependency = record.target
                        if let existing = result.firstIndex(where: {
                            $0.outputURL == dependency.outputURL && $0.sdkRoot == dependency.sdkRoot
                                && $0.sdkVariant == dependency.sdkVariant && $0.architecture == dependency.architecture
                        }) {
                            result[existing].compilerCommand = dependency.compilerCommand
                            result[existing].rendererEnvironment = dependency.rendererEnvironment
                            result[existing].isDynamicPackageProduct = dependency.isDynamicPackageProduct
                        } else { result.append(dependency) }
                    }
                }
            }
        }
        return (result, previewRoots)
    }

    private func targetRecords(_ descriptions: NativeSwiftValue, image: URL, runnable: AnyObject?,
                               workspace: AnyObject, priorBuild: AnyObject) async throws -> [TargetRecord] {
        let type = try await runtime.resolve(.swift(.type("PreviewsIDEAPI.IDEBuiltTargetDescription")), in: .path(image))
        let receiver = try NativeType.opaque(named: type.name)
        let module = try await type.resolve(.swift(.getter("productModuleName", as: (() -> String?).self, receiverABI: receiver)))
        let name = try await type.resolve(.swift(.getter("buildableName", as: (() -> String).self, receiverABI: receiver)))
        let sdk = try await type.resolve(.swift(.getter("sdkRoot", as: (() -> String).self, receiverABI: receiver)))
        let variant = try await type.resolve(.swift(.getter("sdkVariant", as: (() -> String?).self, receiverABI: receiver)))
        let architecture = try await type.resolve(.swift(.getter("architecture", as: (() -> String).self, receiverABI: receiver)))
        let command = try await type.resolve(.swift(.getter("linkCommandLine", as: (() -> [String]).self, receiverABI: receiver)))
        let directory = try await type.resolve(.swift(.getter("linkerWorkingDirectory", as: (() -> String?).self, receiverABI: receiver)))
        let dylib = try await type.resolve(.swift(.getter("enableDebugDylib", as: (() -> Bool).self, receiverABI: receiver)))
        let address = try await type.resolve(.swift(.getter("enableAddressSanitizer", as: (() -> Bool).self, receiverABI: receiver)))
        let thread = try await type.resolve(.swift(.getter("enableThreadSanitizer", as: (() -> Bool).self, receiverABI: receiver)))
        let undefined = try await type.resolve(.swift(.getter("enableUndefinedBehaviorSanitizer", as: (() -> Bool).self, receiverABI: receiver)))
        let files = try await type.resolve(.swift(.getter("objectFiles", as: (() -> NativeSwiftValue).self, receiverABI: receiver)))
        let fileType = try await runtime.resolve(.swift(.type("PreviewsIDEAPI.IDEBuiltObjectFileDescription")), in: .path(image))
        let path = try await fileType.resolve(
            .swift(.getter("builtPath.getter : Foundation.URL", as: (() -> NativePreviewBuildURL).self, receiverABI: .opaque(named: fileType.name))))
        let sources = try await fileType.resolve(
            .swift(
                .getter(
                    "sourceFiles.getter : Swift.Set<Foundation.URL>", as: (() -> NativePreviewBuildSources).self, receiverABI: .opaque(named: fileType.name))))
        defer { withExtendedLifetime(descriptions) {} }
        let entries = try descriptions.withCopy { value -> [(NSObject, [Any])] in
            guard let entries = value as? [(NSObject, [Any])] else {
                throw NativeRuntimeError.unsupportedContract("Native built target descriptions have an unsupported array or tuple")
            }
            return entries
        }
        var result: [TargetRecord] = []
        let manifest = try? await buildManifest(workspace: workspace, priorBuild: priorBuild)
        let libraryPath = ProcessInfo.processInfo.environment["LIBRARY_PATH"] ?? ""
        let inherited = libraryPath.isEmpty ? [] : libraryPath.split(separator: ":", omittingEmptySubsequences: false).map {
            $0.isEmpty ? "." : String($0)
        }
        for (buildable, records) in entries {
            let isRunnable = Self.isRunnable(buildable, runnable: runnable)
            let isDynamicPackageProduct = try self.isDynamicPackageProduct(buildable)
            var productDirectory: URL?
            for record in records {
                let nativeFiles = try unsafe files.unsafeInvoke(on: record)
                let objectFiles = try nativeFiles.withCopy { values -> [(URL, Set<URL>)] in
                    guard let values = values as? [Any] else {
                        throw NativeRuntimeError.unsupportedContract("Native object file descriptions are not an array")
                    }
                    return try values.map { try unsafe (path.unsafeInvoke(on: $0).value, sources.unsafeInvoke(on: $0).value) }
                }
                let arch = try unsafe architecture.unsafeInvoke(on: record)
                var target = try unsafe Target(moduleName: module.unsafeInvoke(on: record),
                    buildableName: name.unsafeInvoke(on: record), sdkRoot: sdk.unsafeInvoke(on: record),
                    sdkVariant: variant.unsafeInvoke(on: record), architecture: arch,
                    linkCommandLine: command.unsafeInvoke(on: record), linkerWorkingDirectory: directory.unsafeInvoke(on: record),
                    objects: objectFiles,
                    debugDylibEnabled: dylib.unsafeInvoke(on: record), isRunnable: isRunnable,
                    enableAddressSanitizer: address.unsafeInvoke(on: record), enableThreadSanitizer: thread.unsafeInvoke(on: record),
                    enableUndefinedBehaviorSanitizer: undefined.unsafeInvoke(on: record),
                    isDynamicPackageProduct: isDynamicPackageProduct, buildManifest: manifest, inheritedLibraryPaths: inherited)
                try await target.resolveLinkCommand(swiftOptions: swiftLinkOptions) {
                    if productDirectory == nil {
                        productDirectory = try await executableDirectory(for: buildable, workspace: workspace, priorBuild: priorBuild)
                    }
                    return productDirectory
                }
                result.append((buildable, record, target))
            }
        }
        return result
    }

    private func canonicalBuildable(_ buildable: NSObject) throws -> NSObject {
        guard let blueprint = try NativeObjCGetters.object(buildable, selector: "blueprint"),
              let canonical = try NativeObjCGetters.object(blueprint, selector: "primaryBuildable") as? NSObject else {
            throw NativeRuntimeError.unsupportedContract("A native dependency buildable has no primary buildable")
        }
        return canonical
    }

    private func macroEvaluation(workspace: AnyObject, priorBuild: AnyObject) async throws ->
        (AnyObject, NativeSwiftType, @MainActor (NSObject, NSObject) throws -> (AnyObject, AnyObject)) {
        let parameters = try runtime.object(priorBuild).resolveAndWait(.objc(.method("_buildParametersForBuildable:", as: ((AnyObject) -> AnyObject).self)))
        guard let service = try NativeObjCGetters.object(workspace, selector: "buildSystemService"),
              let levelClass = NSClassFromString("IDEMacroEvaluation_Level_Blueprint") else {
            throw NativeRuntimeError.unsupportedContract("The native build has no macro evaluation context")
        }
        let serviceType = try await runtime.resolve(
            .swift(.type("IDEXCBuildSupportCore.IDEXCBuildSystemWorkspaceService")), in: .path(installation.framework("IDEXCBuildSupportCore", in: "PlugIns")))
        let allocateLevel = try runtime.object(levelClass as AnyObject).resolveAndWait(.objc(.method("alloc", as: (() -> AnyObject).self)))
        return (service, serviceType, { [runtime] buildable, blueprint in
            let buildParameters = try unsafe parameters.unsafeInvoke(buildable)
            let allocatedLevel = try unsafe allocateLevel.unsafeInvoke()
            let initializeLevel = try runtime.object(allocatedLevel).resolveAndWait(.objc(.method("initWithBlueprint:", as: ((AnyObject) -> AnyObject?).self)))
            guard let level = try unsafe initializeLevel.unsafeInvoke(blueprint) else {
                throw NativeRuntimeError.invocation("IDEMacroEvaluation_Level_Blueprint.initWithBlueprint: returned nil")
            }
            return (buildParameters, level)
        })
    }

    private func expressionEvaluator(_ serviceType: NativeSwiftType) async throws ->
        NativeSwiftMethod<@concurrent (String, AnyObject, AnyObject?, NativePreviewMacroOverrides) async throws -> String> {
        try await serviceType.resolve(
            .swift(
                .method(
                    "evaluateMacroExpressionAsString(_: Swift.String, level: __C.IDEMacroEvaluation_Level, buildParameters: __C.IDEBuildParameters?, overrides: [Swift.String : Swift.String]?) async throws -> Swift.String",
                    as: (@concurrent (String, AnyObject, AnyObject?, NativePreviewMacroOverrides) async throws -> String).self)))
    }

    private func macroListEvaluator(_ serviceType: NativeSwiftType) async throws ->
        NativeSwiftMethod<@concurrent (String, AnyObject, AnyObject?, NativePreviewMacroOverrides) async throws -> [String]> {
        try await serviceType.resolve(
            .swift(.method(
                "evaluateMacroAsStringList(_: Swift.String, level: __C.IDEMacroEvaluation_Level, buildParameters: __C.IDEBuildParameters?, overrides: [Swift.String : Swift.String]?) async throws -> [Swift.String]",
                as: (@concurrent (String, AnyObject, AnyObject?, NativePreviewMacroOverrides) async throws -> [String]).self)))
    }

    private func expressionListEvaluator(_ serviceType: NativeSwiftType) async throws ->
        NativeSwiftMethod<@concurrent (String, AnyObject, AnyObject?, NativePreviewMacroOverrides) async throws -> [String]> {
        try await serviceType.resolve(
            .swift(
                .method(
                    "evaluateMacroExpressionAsStringList(_: Swift.String, level: __C.IDEMacroEvaluation_Level, buildParameters: __C.IDEBuildParameters?, overrides: [Swift.String : Swift.String]?) async throws -> [Swift.String]",
                    as: (@concurrent (String, AnyObject, AnyObject?, NativePreviewMacroOverrides) async throws -> [String]).self)))
    }

    private func executableDirectory(for buildable: NSObject, workspace: AnyObject, priorBuild: AnyObject) async throws -> URL {
        guard let blueprint = try NativeObjCGetters.object(buildable, selector: "blueprint") as? NSObject else {
            throw NativeRuntimeError.unsupportedContract("The universal product has no build target")
        }
        let (service, serviceType, context) = try await macroEvaluation(workspace: workspace, priorBuild: priorBuild)
        let (parameters, level) = try context(buildable, blueprint)
        let evaluate = try await expressionEvaluator(serviceType)
        let path = try unsafe await evaluate.unsafeInvoke(on: service, "$(TARGET_BUILD_DIR)/$(EXECUTABLE_PATH)",
            level, parameters, NativePreviewMacroOverrides(value: nil))
        guard path.hasPrefix("/") else {
            throw NativeRuntimeError.unsupportedContract("Xcode did not provide the built executable path for the universal product")
        }
        return URL(filePath: path).deletingLastPathComponent()
    }

    private func compilerWorkingDirectory(evaluate: @MainActor (String) async throws -> String) async throws -> URL? {
        let override = try await evaluate("COMPILER_WORKING_DIRECTORY")
        let directory = override.isEmpty ? try await evaluate("PROJECT_DIR") : override
        guard directory.hasPrefix("/") else { return nil }
        return URL(filePath: directory, directoryHint: .isDirectory).standardizedFileURL
    }

    private func declaredInputs(for buildables: NativeSwiftValue, workspace: AnyObject, priorBuild: AnyObject,
                                compilerCommands: [NativePreviewBuildInputs.CompilerCommand]) async throws ->
        (files: Set<URL>, missing: Set<URL>, products: Set<URL>, generated: Set<URL>, exclusions: Set<URL>,
         generatedFiles: Set<URL>, generatedMissingFiles: Set<URL>, discovery: Set<URL>)? {
        let (graph, roots) = try await dependencyGraph(for: buildables, workspace: workspace, priorBuild: priorBuild)
        defer { withExtendedLifetime(graph) {} }
        let dependencies = try await runtime.object(graph).resolve(
            .swift(.method("dependencies(of: __C.IDEBuildable) -> [__C.IDEBuildable]", as: ((AnyObject) -> NativeSwiftValue).self)))
        let (service, serviceType, context) = try await macroEvaluation(workspace: workspace, priorBuild: priorBuild)
        let evaluateRoot = try await serviceType.resolve(
            .swift(
                .method(
                    "evaluateMacroAsString(_: Swift.String, level: __C.IDEMacroEvaluation_Level, buildParameters: __C.IDEBuildParameters?, overrides: [Swift.String : Swift.String]?) async throws -> Swift.String",
                    as: (@concurrent (String, AnyObject, AnyObject?, NativePreviewMacroOverrides) async throws -> String).self)))
        var files: Set<URL> = []
        var outputDirectories: Set<URL> = []
        var commands = compilerCommands
        var products: Set<URL> = []
        var pending = roots
        var seen: Set<ObjectIdentifier> = []
        while let buildable = pending.popLast() {
            try Task.checkCancellation()
            guard seen.insert(ObjectIdentifier(buildable)).inserted else { continue }
            let values = try unsafe dependencies.unsafeInvoke(buildable)
            guard let children = try values.withCopy({ $0 as? [NSObject] }),
                  let blueprint = try NativeObjCGetters.object(buildable, selector: "blueprint") as? NSObject else { return nil }
            pending.append(contentsOf: children)
            let (buildParameters, level) = try context(buildable, blueprint)
            for macro in ["DERIVED_DATA_DIR", "SYMROOT", "OBJROOT", "SHARED_PRECOMPS_DIR"] {
                let path = try unsafe await evaluateRoot.unsafeInvoke(on: service, macro, level,
                    buildParameters, NativePreviewMacroOverrides(value: nil))
                if path.isEmpty { continue }
                guard path.hasPrefix("/") else { return nil }
                outputDirectories.insert(URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL)
            }
            let evaluateFlags = try await macroListEvaluator(serviceType)
            let toolchain = try unsafe await evaluateFlags.unsafeInvoke(on: service, "SWIFT_TOOLCHAIN_FLAGS", level,
                buildParameters, NativePreviewMacroOverrides(value: nil))
            let additional = try unsafe await evaluateFlags.unsafeInvoke(on: service, "OTHER_SWIFT_FLAGS", level,
                buildParameters, NativePreviewMacroOverrides(value: nil))
            let flags = toolchain + additional
            if flags.contains(where: { $0.hasPrefix("@") }) {
                guard !flags.contains("-frontend"), !flags.contains("-disallow-use-new-driver") else { return nil }
                // Relative @files use the compiler process CWD before -working-directory is parsed.
                let directory = try await compilerWorkingDirectory { macro in
                    try unsafe await evaluateRoot.unsafeInvoke(on: service, macro, level,
                        buildParameters, NativePreviewMacroOverrides(value: nil))
                }
                guard let directory else { return nil }
                commands.append(.init(arguments: flags, workingDirectory: directory, responseFileSyntax: .swiftDriver))
            }
            guard blueprint.responds(to: NSSelectorFromString("pbxTarget")) else { continue }
            guard let target = try NativeObjCGetters.object(blueprint, selector: "pbxTarget") else { return nil }
            let phases: [NSObject] = try NativeObjCGetters.array(target, selector: "buildPhases")
            let groups: [NSObject] = try NativeObjCGetters.array(target, selector: "fileSystemSynchronizedGroupsArray")
            var references: Set<ObjectIdentifier> = []
            func addReference(_ reference: NSObject) throws -> Bool {
                guard references.insert(ObjectIdentifier(reference)).inserted else { return true }
                if reference.responds(to: NSSelectorFromString("children")) {
                    let children: [NSObject] = try NativeObjCGetters.array(reference, selector: "children")
                    if !children.isEmpty {
                        for child in children {
                            guard try addReference(child) else { return false }
                        }
                        return true
                    }
                }
                let absolutePath = try runtime.object(reference).resolveAndWait(
                    .objc(.method("absolutePathForBuildParameters:", as: ((AnyObject) -> AnyObject?).self)))
                guard let path = try unsafe absolutePath.unsafeInvoke(buildParameters) as? String, path.hasPrefix("/") else { return false }
                let url = URL(filePath: path).standardizedFileURL
                if try NativeObjCGetters.boolean(reference, selector: "isProductReference")
                    || NativeObjCGetters.optionalString(reference, selector: "sourceTree") == "BUILT_PRODUCTS_DIR" {
                    products.insert(url)
                } else {
                    files.insert(url)
                }
                return true
            }
            for group in groups {
                guard try addReference(group) else { return nil }
            }
            for phase in phases {
                if try NativeObjCGetters.boolean(phase, selector: "runOnlyForDeploymentPostprocessing") {
                    let deployment = try await serviceType.resolve(
                        .swift(
                            .method(
                                "evaluateMacroAsBoolean(_: Swift.String, level: __C.IDEMacroEvaluation_Level, buildParameters: __C.IDEBuildParameters?, overrides: [Swift.String : Swift.String]?) async throws -> Swift.Bool",
                                as: (@concurrent (String, AnyObject, AnyObject?, NativePreviewMacroOverrides) async throws -> Bool).self)))
                    let postprocessing = try unsafe await deployment.unsafeInvoke(on: service, "DEPLOYMENT_POSTPROCESSING", level,
                        buildParameters, NativePreviewMacroOverrides(value: nil))
                    if !postprocessing { continue }
                }
                if phase.responds(to: NSSelectorFromString("inputPaths")) {
                    let inputs: [String] = try NativeObjCGetters.array(phase, selector: "inputPaths")
                    let inputLists: [String] = try NativeObjCGetters.array(phase, selector: "inputFileListPaths")
                    let outputs: [String] = try NativeObjCGetters.array(phase, selector: "outputPaths")
                    let outputLists: [String] = try NativeObjCGetters.array(phase, selector: "outputFileListPaths")
                    guard inputLists.isEmpty, outputLists.isEmpty,
                          try !NativeObjCGetters.boolean(phase, selector: "alwaysOutOfDate") else { return nil }
                    let evaluate = try await expressionEvaluator(serviceType)
                    // File-list expansion belongs to the build service, as does each script's output-node analysis.
                    var hasOutput = false
                    for expression in outputs {
                        let path = try unsafe await evaluate.unsafeInvoke(on: service, expression, level, buildParameters, NativePreviewMacroOverrides(value: nil))
                        if path.isEmpty { continue }
                        guard path.hasPrefix("/") else { return nil }
                        hasOutput = true
                    }
                    guard hasOutput else { return nil }
                    for expression in inputs {
                        let path = try unsafe await evaluate.unsafeInvoke(on: service, expression, level, buildParameters, NativePreviewMacroOverrides(value: nil))
                        guard path.hasPrefix("/") else { return nil }
                        files.insert(URL(filePath: path).standardizedFileURL)
                    }
                }
                let buildFiles: [NSObject] = try NativeObjCGetters.array(phase, selector: "buildFiles")
                for file in buildFiles {
                    if let reference = try NativeObjCGetters.object(file, selector: "fileReference") as? NSObject {
                        guard try addReference(reference) else { return nil }
                    } else if try NativeObjCGetters.object(file, selector: "productReference") == nil {
                        return nil
                    }
                }
            }
        }
        guard let nativeFiles = try await completedBuildInputs(workspace: workspace, priorBuild: priorBuild,
            compilerCommands: commands) else { return nil }
        let inputs = NativePreviewBuildInputs.Inputs(files: files.union(nativeFiles.files), missing: nativeFiles.missing,
            generatedPaths: nativeFiles.generatedPaths, discoveryFiles: nativeFiles.discoveryFiles)
        let exclusions = outputDirectories.union(inputs.generatedPaths)
        return (inputs.files.subtracting(inputs.generatedFiles), inputs.missing.subtracting(inputs.generatedMissingFiles),
            products, inputs.generatedPaths, exclusions, inputs.generatedFiles, inputs.generatedMissingFiles, inputs.discoveryFiles)
    }

    private func buildManifest(workspace: AnyObject, priorBuild: AnyObject) async throws -> URL? {
        guard let field = Mirror(reflecting: priorBuild).children.first(where: { $0.label == "buildDescriptionID" }),
              let identifier = Mirror(reflecting: field.value).children.first?.value as? String,
              !identifier.isEmpty, !identifier.contains("/") else { return nil }
        let getCache = try await runtime.object(workspace).resolve(
            .swift(.getter("(extension in IDEXCBuildSupportCore):__C.IDEWorkspace.xcbuildDataCachePath.getter : __C.DVTFilePath?", as: (() -> AnyObject?).self))
        )
        guard let cachePath = try unsafe getCache.unsafeInvoke(),
              let cacheURL = try NativeObjCGetters.object(cachePath, selector: "fileURL") as? URL,
              cacheURL.isFileURL, cacheURL.path.hasPrefix("/") else { return nil }
        return cacheURL.appendingPathComponent(identifier + ".xcbuilddata", isDirectory: true)
            .appendingPathComponent("manifest.json")
    }

    private func completedBuildInputs(workspace: AnyObject, priorBuild: AnyObject,
                                      compilerCommands: [NativePreviewBuildInputs.CompilerCommand]) async throws -> NativePreviewBuildInputs.Inputs? {
        guard let manifest = try await buildManifest(workspace: workspace, priorBuild: priorBuild) else { return nil }
        // System library install names can refer to immutable dyld-cache images without a standalone file.
        return NativePreviewBuildInputs.files(manifest: manifest, compilerCommands: compilerCommands,
            immutableRoots: [installation.contentsDirectory, URL(filePath: "/usr/lib"),
                URL(filePath: "/System/Library/Frameworks"), URL(filePath: "/System/Library/PrivateFrameworks"),
                URL(filePath: "/System/Library/SubFrameworks")])
    }

    private func dependencyGraph(for buildables: NativeSwiftValue, workspace: AnyObject,
                                 priorBuild: AnyObject) async throws -> (AnyObject, [NSObject]) {
        guard let service = try NativeObjCGetters.object(workspace, selector: "buildSystemService"),
              let parameters = try NativeObjCGetters.object(priorBuild, selector: "buildParameters") else {
            throw NativeRuntimeError.unsupportedContract("The native build has no dependency query context")
        }
        guard let selectedBuildables = try buildables.withCopy({ $0 as? [NSObject] }) else {
            throw NativeRuntimeError.unsupportedContract("Native buildables are not an array of objects")
        }
        var selectedIdentities: Set<ObjectIdentifier> = []
        let canonicalBuildables = try selectedBuildables.map(canonicalBuildable).filter {
            selectedIdentities.insert(ObjectIdentifier($0)).inserted
        }
        let implicit = try runtime.object(priorBuild).resolveAndWait(.objc(.method("buildImplicitDependencies", as: (() -> Bool).self)))
        let serviceType = try await runtime.resolve(
            .swift(.type("IDEXCBuildSupportCore.IDEXCBuildSystemWorkspaceService")), in: .path(installation.framework("IDEXCBuildSupportCore", in: "PlugIns")))
        let query = try await serviceType.resolve(
            .swift(
                .method(
                    "computeDependencyGraph(for: [__C.IDEBuildable], buildParameters: __C.IDEBuildParameters, includeImplicitDependencies: Swift.Bool) async throws -> IDEFoundation.IDEBuildableDependencyGraph",
                    as: (@concurrent (NativeSwiftValue, AnyObject, Bool) async throws -> AnyObject).self)))
        // Scheme products retain the incoming edges from a package's dynamic product to its source module.
        let selected = try await buildableArray(canonicalBuildables, matching: buildables)
        let graph = try unsafe await query.unsafeInvoke(on: service, selected, parameters, implicit.unsafeInvoke())
        return (graph, canonicalBuildables)
    }

    private func dependencies(for source: TargetRecord, records: [TargetRecord], buildables: NativeSwiftValue, image: URL, priorBuild: AnyObject,
                              workspace: AnyObject, scheme: AnyObject, destination: AnyObject, forSnippet: Bool = false) async throws ->
        (records: [TargetRecord], roots: [Target], linkDependencies: [Target], resources: [URL]) {
        let (graph, canonicalBuildables) = try await dependencyGraph(for: buildables, workspace: workspace, priorBuild: priorBuild)
        let canonicalSource = try canonicalBuildable(source.buildable)
        let directDependencies = try await runtime.object(graph).resolve(
            .swift(.method("dependencies(of: __C.IDEBuildable) -> [__C.IDEBuildable]", as: ((AnyObject) -> NativeSwiftValue).self)))
        let directDependents = try await runtime.object(graph).resolve(
            .swift(.method("dependents(of: __C.IDEBuildable) -> [__C.IDEBuildable]", as: ((AnyObject) -> NativeSwiftValue).self)))
        try Task.checkCancellation()
        let resourceClass: AnyClass? = NSClassFromString("IDESwiftPackageCore.IDESwiftPackageResourceBundleProductBlueprint")
        // The build graph also contains build tools and aggregate targets.
        // Only native library products contribute code to the renderer image.
        let linkableProducts: Set<String> = ["com.apple.product-type.objfile", "com.apple.product-type.library.static",
            "com.apple.product-type.library.dynamic", "com.apple.product-type.framework", "com.apple.product-type.framework.static"]
        var seen: Set<ObjectIdentifier> = []
        var pending = Array(canonicalBuildables.reversed())
        var edges: [ObjectIdentifier: [NSObject]] = [:]
        var codeIdentities: Set<ObjectIdentifier> = []
        var jitBuildables: Set<ObjectIdentifier> = []
        var resourceBlueprints: [ObjectIdentifier: NSObject] = [:]
        while let buildable = pending.popLast() {
            try Task.checkCancellation()
            let identifier = ObjectIdentifier(buildable)
            guard seen.insert(identifier).inserted else { continue }
            let nativeDependencies = try unsafe directDependencies.unsafeInvoke(buildable)
            guard let dependencies = try nativeDependencies.withCopy({ $0 as? [NSObject] }) else {
                throw NativeRuntimeError.unsupportedContract("The native dependency graph edge is not an array of buildables")
            }
            edges[identifier] = dependencies
            pending.append(contentsOf: dependencies.reversed())
            guard let blueprint = try NativeObjCGetters.object(buildable, selector: "blueprint") as? NSObject else {
                throw NativeRuntimeError.unsupportedContract("A native dependency buildable has no blueprint")
            }
            if let resourceClass, blueprint.isKind(of: resourceClass) {
                resourceBlueprints[identifier] = blueprint
            } else {
                let productType = try runtime.object(buildable).resolveAndWait(.objc(.method("productTypeIdentifier", as: (() -> String?).self)))
                if let product = try unsafe productType.unsafeInvoke() {
                    if linkableProducts.contains(product) { codeIdentities.insert(identifier) }
                    if product == "com.apple.product-type.framework" || product == "com.apple.product-type.library.dynamic" {
                        jitBuildables.insert(identifier)
                    }
                }
            }
        }
        let codeEdges = edges.mapValues { $0.filter { codeIdentities.contains(ObjectIdentifier($0)) } }
        var dependents: [ObjectIdentifier: [NSObject]] = [:]
        seen = []
        pending = [canonicalSource]
        while let buildable = pending.popLast() {
            try Task.checkCancellation()
            let identifier = ObjectIdentifier(buildable)
            guard seen.insert(identifier).inserted else { continue }
            let nativeParents = try unsafe directDependents.unsafeInvoke(buildable)
            guard let parents = try nativeParents.withCopy({ $0 as? [NSObject] }) else {
                throw NativeRuntimeError.unsupportedContract("The native dependency graph parent edge is not an array of buildables")
            }
            dependents[identifier] = parents
            pending.append(contentsOf: parents.reversed())
        }
        var candidates: [ObjectIdentifier: [TargetRecord]] = [:]
        func addRecords(_ records: [TargetRecord]) throws {
            for record in records where record.target.sdkRoot == source.target.sdkRoot
                && record.target.sdkVariant == source.target.sdkVariant && record.target.architecture == source.target.architecture {
                let identifier = ObjectIdentifier(try canonicalBuildable(record.buildable))
                candidates[identifier, default: []].append(record)
            }
        }
        try addRecords(records)
        // Preserve the selected source's compile command and environment already collected by targets().
        candidates[ObjectIdentifier(canonicalSource)] = [source]
        var queriedDescriptions: [NativeSwiftValue] = []
        defer { withExtendedLifetime((graph, queriedDescriptions)) {} }
        // Native product types define JIT boundaries even when a framework contains a static archive.
        let ownerRoots = Self.previewRootBuildables(for: canonicalSource, dependencies: [:], dependents: dependents,
            jitBuildables: jitBuildables)
        func reachable(from roots: [NSObject], through dependencies: [ObjectIdentifier: [NSObject]],
                       excluding excludedRoots: Set<ObjectIdentifier> = []) -> [NSObject] {
            var pending = Array(roots.reversed())
            var seen: Set<ObjectIdentifier> = []
            var result: [NSObject] = []
            while let buildable = pending.popLast() {
                let identifier = ObjectIdentifier(buildable)
                guard !excludedRoots.contains(identifier), seen.insert(identifier).inserted else { continue }
                result.append(buildable)
                pending.append(contentsOf: dependencies[identifier, default: []].reversed())
            }
            return result
        }
        let missingCode = reachable(from: ownerRoots, through: codeEdges).filter { candidates[ObjectIdentifier($0)] == nil }
        if !missingCode.isEmpty {
            let nativeCode = try await buildableArray(missingCode, matching: buildables)
            let descriptions = try await targetDescriptions(for: nativeCode, workspace: workspace, priorBuild: priorBuild, image: image)
            queriedDescriptions.append(descriptions)
            try addRecords(await targetRecords(descriptions, image: image, runnable: nil,
                workspace: workspace, priorBuild: priorBuild))
        }
        let selectedRootBuildables = Self.previewRootBuildables(for: canonicalSource, dependencies: codeEdges, dependents: dependents,
            jitBuildables: jitBuildables)
        let unavailableRoots = Set(selectedRootBuildables.filter { candidates[ObjectIdentifier($0)] == nil }.map(ObjectIdentifier.init))
        var rootBuildables = selectedRootBuildables.filter { !unavailableRoots.contains(ObjectIdentifier($0)) }
        if ownerRoots.count > 1 {
            let namedOwners = try rootBuildables.map { buildable in
                let name = try runtime.object(buildable).resolveAndWait(.objc(.method("displayName", as: (() -> String).self)))
                return try unsafe (buildable: buildable, displayName: name.unsafeInvoke())
            }
            // Native library hosts have the same priority, then compare their cached buildable display names.
            rootBuildables = namedOwners.sorted { $0.displayName < $1.displayName }.map(\.buildable)
        }
        let reachableBuildables = reachable(from: rootBuildables, through: edges, excluding: unavailableRoots)
        let code = reachable(from: rootBuildables, through: codeEdges, excluding: unavailableRoots)
        var dependencies: [TargetRecord] = []
        var targetsByBuildable: [ObjectIdentifier: Target] = [:]
        for buildable in code {
            // A package product can contribute graph edges without producing its own linked artifact.
            guard let matches = candidates[ObjectIdentifier(buildable)] else { continue }
            guard matches.count == 1, let record = matches.first else {
                throw NativeRuntimeError.unsupportedContract("The native build returned \(matches.count) matching products for dependency \(buildable) of \(source.target.buildableName)")
            }
            guard let output = record.target.outputURL else {
                throw NativeRuntimeError.unsupportedContract("Native dependency \(record.target.buildableName) has no linked product")
            }
            var target = record.target
            if !forSnippet, target.compilerCommand.arguments.isEmpty, try NativePreviewBinary.isStaticArchive(at: output, architecture: target.architecture),
               target.sourceFiles.contains(where: { $0.pathExtension == "swift" }) {
                target.compilerCommand = try await compilerCommand(for: record, priorBuild: priorBuild,
                    workspace: workspace, image: image)
            }
            if ObjectIdentifier(buildable) != ObjectIdentifier(canonicalSource) {
                target.rendererEnvironment = try sanitizerEnvironment(for: buildable, priorBuild: priorBuild, scheme: scheme, destination: destination)
            }
            dependencies.append((record.buildable, record.native, target))
            targetsByBuildable[ObjectIdentifier(buildable)] = target
        }
        var resources: [URL] = []
        var resourcesByBuildable: [ObjectIdentifier: URL] = [:]
        for buildable in reachableBuildables {
            let identifier = ObjectIdentifier(buildable)
            if let blueprint = resourceBlueprints[identifier] {
                let resource = try await resourceURL(for: blueprint, buildable: buildable, priorBuild: priorBuild)
                resourcesByBuildable[identifier] = resource
                if !resources.contains(resource) { resources.append(resource) }
            }
        }
        let sourceOwnerIdentities = Set(ownerRoots.map(ObjectIdentifier.init))
        let roots = rootBuildables.compactMap { buildable -> Target? in
                guard var root = targetsByBuildable[ObjectIdentifier(buildable)] else { return nil }
                root.containsPreviewSource = sourceOwnerIdentities.contains(ObjectIdentifier(buildable))
                root.dependencies = Self.linkBuildables(for: buildable, dependencies: codeEdges, jitBuildables: jitBuildables)
                    .compactMap { targetsByBuildable[ObjectIdentifier($0)] }
                var seenResources: Set<URL> = []
                root.resourceURLs = reachable(from: [buildable], through: edges, excluding: unavailableRoots)
                    .compactMap { resourcesByBuildable[ObjectIdentifier($0)] }
                    .filter { seenResources.insert($0).inserted }
                return root
            }
        guard !roots.isEmpty else {
            throw NativeRuntimeError.unsupportedContract("The native preview graph has no available linked roots for \(source.target.buildableName)")
        }
        let linkDependencies = try Self.linkDependencies(for: canonicalSource, dependencies: codeEdges, jitBuildables: jitBuildables,
            targets: targetsByBuildable, forSnippet: forSnippet)
        return (dependencies, roots, linkDependencies, resources)
    }

    static func linkDependencies(for source: NSObject, dependencies: [ObjectIdentifier: [NSObject]],
                                 jitBuildables: Set<ObjectIdentifier>, targets: [ObjectIdentifier: Target],
                                 forSnippet: Bool) throws -> [Target] {
        // The renderer gives a static framework its own image. A standalone executable
        // must instead link through that archive to the libraries it references.
        var boundaries = jitBuildables
        if forSnippet {
            for id in jitBuildables {
                if let target = targets[id], let file = target.outputURL,
                   try NativePreviewBinary.isStaticLibrary(at: file, architecture: target.architecture) {
                    boundaries.remove(id)
                }
            }
        }
        return linkBuildables(for: source, dependencies: dependencies, jitBuildables: boundaries)
            .compactMap { targets[ObjectIdentifier($0)] }
    }

    static func previewRootBuildables(for source: NSObject, dependencies: [ObjectIdentifier: [NSObject]],
                                     dependents: [ObjectIdentifier: [NSObject]], jitBuildables: Set<ObjectIdentifier>) -> [NSObject] {
        var pending = [source]
        var seen: Set<ObjectIdentifier> = []
        var ancestors: [NSObject] = []
        while let buildable = pending.popLast() {
            let identifier = ObjectIdentifier(buildable)
            guard seen.insert(identifier).inserted else { continue }
            if jitBuildables.contains(identifier) { ancestors.append(buildable) }
            else { pending.append(contentsOf: dependents[identifier, default: []].reversed()) }
        }
        if !ancestors.isEmpty { return ancestors }
        return [source] + linkBuildables(for: source, dependencies: dependencies, jitBuildables: jitBuildables)
            .filter { jitBuildables.contains(ObjectIdentifier($0)) }
    }

    static func linkBuildables(for source: NSObject, dependencies: [ObjectIdentifier: [NSObject]],
                              jitBuildables: Set<ObjectIdentifier>) -> [NSObject] {
        var pending = Array(dependencies[ObjectIdentifier(source), default: []].reversed())
        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(source)]
        var result: [NSObject] = []
        while let buildable = pending.popLast() {
            let identifier = ObjectIdentifier(buildable)
            guard seen.insert(identifier).inserted else { continue }
            result.append(buildable)
            // A JIT root owns its static children; a direct source edge can still reach those children independently.
            if !jitBuildables.contains(identifier) {
                pending.append(contentsOf: dependencies[identifier, default: []].reversed())
            }
        }
        return result
    }

    private func isDynamicPackageProduct(_ buildable: NSObject) throws -> Bool {
        let productType = try runtime.object(buildable).resolveAndWait(.objc(.method("productTypeIdentifier", as: (() -> String?).self)))
        guard let identifier = try unsafe productType.unsafeInvoke(),
              identifier == "com.apple.product-type.framework" || identifier == "com.apple.product-type.library.dynamic" else { return false }
        guard let blueprint = try NativeObjCGetters.object(buildable, selector: "blueprint") as? NSObject,
              blueprint.responds(to: NSSelectorFromString("isValid")) else { return false }
        let valid = try runtime.object(blueprint).resolveAndWait(.objc(.method("isValid", as: (() -> Bool).self)))
        guard try unsafe valid.unsafeInvoke(),
              let provider = try NativeObjCGetters.object(blueprint, selector: "blueprintProvider") as? NSObject else { return false }
        guard let package = NSProtocolFromString("IDESourcePackage") else {
            throw NativeRuntimeError.unsupportedContract("The native source package protocol is unavailable")
        }
        return type(of: provider).conforms(to: package)
    }

    private func buildableArray(_ objects: [NSObject], matching nativeArray: NativeSwiftValue) async throws -> NativeSwiftValue {
        guard let collection = try nativeArray.withCopy({ $0 as? any Collection }) else {
            throw NativeRuntimeError.unsupportedContract("Native buildables are not a collection")
        }
        defer { withExtendedLifetime(nativeArray) {} }
        // Preserve the imported IDEBuildable element type at the Swift ABI boundary.
        func makeArray<Values: Collection>(_: Values) async throws -> NativeSwiftValue {
            let values: [Values.Element] = try objects.map {
                guard let value = $0 as? Values.Element else {
                    throw NativeRuntimeError.unsupportedContract("The native buildable array does not accept a dependency buildable")
                }
                return value
            }
            return try await nativePreviewOwnedValue(values)
        }
        return try await _openExistential(collection, do: makeArray)
    }

    private func resourceURL(for blueprint: NSObject, buildable: NSObject, priorBuild: AnyObject) async throws -> URL {
        let parameters = try runtime.object(priorBuild).resolveAndWait(.objc(.method("_buildParametersForBuildable:", as: ((AnyObject) -> AnyObject).self)))
        let evaluate = try await runtime.object(blueprint).resolve(
            .swift(
                .method(
                    "evaluateMacroExpressionAsString(_: Swift.String, buildParameters: __C.IDEBuildParameters?, overrides: [Swift.String : Swift.String]?) async throws -> Swift.String",
                    as: (@concurrent (String, AnyObject?, NativePreviewMacroOverrides) async throws -> String).self)))
        let path = try unsafe await evaluate.unsafeInvoke("$(TARGET_BUILD_DIR)/$(FULL_PRODUCT_NAME)", parameters.unsafeInvoke(buildable),
            NativePreviewMacroOverrides(value: nil))
        try Task.checkCancellation()
        guard path.hasPrefix("/") else {
            throw NativeRuntimeError.unsupportedContract("The native resource product path is not absolute: \(path)")
        }
        return URL(filePath: path).resolvingSymlinksInPath()
    }

    private func compilerCommand(for record: TargetRecord, priorBuild: AnyObject, workspace: AnyObject,
                                 source: URL? = nil, image: URL) async throws -> NativePreviewBuildInputs.CompilerCommand {
        let type = try await runtime.resolve(.swift(.type("PreviewsIDEAPI.IDEBuiltTargetDescription")), in: .path(image))
        let buildVariant = try await type.resolve(.swift(.getter("buildVariant", as: (() -> String).self, receiverABI: .opaque(named: type.name))))
        return try await compilerCommand(for: record.target, buildable: record.buildable,
            buildVariant: unsafe buildVariant.unsafeInvoke(on: record.native), priorBuild: priorBuild, workspace: workspace, source: source)
    }

    private func sanitizerEnvironment(for buildable: AnyObject, priorBuild: AnyObject, scheme: AnyObject,
                                      destination: AnyObject) throws -> [String: String] {
        guard let action = try NativeObjCGetters.object(scheme, selector: "launchSchemeAction") else { return [:] }
        let address = try runtime.object(action).resolveAndWait(.objc(.method("enableAddressSanitizer", as: (() -> Bool).self)))
        let thread = try runtime.object(action).resolveAndWait(.objc(.method("enableThreadSanitizer", as: (() -> Bool).self)))
        var sanitizers: [String] = []
        if try unsafe thread.unsafeInvoke() {
            let allowed = try runtime.object(action).resolveAndWait(.objc(.method("threadSanitizerAllowedForRunDestination:", as: ((AnyObject) -> Bool).self)))
            if try unsafe allowed.unsafeInvoke(destination) { sanitizers.append("Thread") }
        }
        if try unsafe address.unsafeInvoke() { sanitizers.append("Address") }
        guard !sanitizers.isEmpty else { return [:] }
        guard let actionClass = NSClassFromString("IDESchemeAction") else {
            throw NativeRuntimeError.unavailable("Xcode scheme action class is unavailable")
        }
        let parameters = try runtime.object(priorBuild).resolveAndWait(.objc(.method("_buildParametersForBuildable:", as: ((AnyObject) -> AnyObject).self)))
        let buildParameters = try unsafe parameters.unsafeInvoke(buildable)
        let environment = NSMutableDictionary()
        for sanitizer in sanitizers {
            let add = try unsafe runtime.object(actionClass as AnyObject).resolveAndWait(
                .objc(
                    .method(
                        "add\(sanitizer)SanitizerEnvironmentVariables:buildParameters:buildable:debugAppExtensions:debugging:testingSpecifier:error:",
                        as: ((NSMutableDictionary, AnyObject, AnyObject, Bool, Bool, AnyObject?, UnsafeMutableRawPointer?) -> Bool).self)))
            var errorAddress: UnsafeRawPointer?
            let success = try withUnsafeMutablePointer(to: &errorAddress) {
                try unsafe add.unsafeInvoke(environment, buildParameters, buildable, false, false, nil, UnsafeMutableRawPointer($0))
            }
            guard success else {
                if let errorAddress = unsafe errorAddress { throw unsafe Unmanaged<NSError>.fromOpaque(errorAddress).takeUnretainedValue() }
                throw NativeRuntimeError.invocation("Xcode could not create the \(sanitizer) Sanitizer launch environment")
            }
        }
        guard let values = environment as NSDictionary as? [String: String] else {
            throw NativeRuntimeError.unsupportedContract("Xcode's sanitizer launch environment is not a string dictionary")
        }
        return values
    }

    // A project reload can invalidate the original scheme even after a successful
    // build. Query a copy of its build configuration instead of reopening the scheme.
    private func previewConfiguration(_ config: NSCopying, overriding settings: [String: String]) throws -> AnyObject {
        let copy = config.copy(with: nil) as AnyObject
        guard copy !== config as AnyObject,
              let parameters = try NativeObjCGetters.object(copy, selector: "buildParameters"),
              let properties = try NativeObjCGetters.object(parameters, selector: "overridingProperties") else {
            throw NativeRuntimeError.unsupportedContract("Xcode did not provide independent preview build parameters")
        }
        let table: AnyObject
        if let macros = try NativeObjCGetters.object(properties, selector: "synthesizedMacros") {
            guard let mutable = try NativeObjCGetters.object(macros, selector: "mutableCopy") else {
                throw NativeRuntimeError.unsupportedContract("Xcode did not copy the build's synthesized macros")
            }
            table = mutable
        } else {
            guard let type = NSClassFromString("DVTMutableMacroDefinitionTable"),
                  let macros = try NativeObjCGetters.object(type as AnyObject, selector: "new") else {
                throw NativeRuntimeError.unsupportedContract("Xcode did not provide a mutable macro definition table")
            }
            table = macros
        }
        let define = try runtime.object(table).resolveAndWait(
            .objc(.method("setMacroNamesAndValuesFromDictionary:", as: ((AnyObject) -> Void).self)))
        try unsafe define.unsafeInvoke(settings as NSDictionary)
        let replaceMacros = try runtime.object(properties).resolveAndWait(
            .objc(.method("copyWithSynthesizedMacros:", as: ((AnyObject) -> AnyObject).self)))
        let replaceProperties = try runtime.object(parameters).resolveAndWait(
            .objc(.method("copyWithOverridingProperties:", as: ((AnyObject) -> AnyObject).self)))
        let replaceParameters = try runtime.object(copy).resolveAndWait(
            .objc(.method("setBuildParameters:", as: ((AnyObject) -> Void).self)))
        let clearDescription = try runtime.object(copy).resolveAndWait(
            .objc(.method("setBuildDescriptionID:", as: ((AnyObject?) -> Void).self)))
        let updated = try unsafe replaceMacros.unsafeInvoke(table)
        let buildParameters = try unsafe replaceProperties.unsafeInvoke(updated)
        try unsafe replaceParameters.unsafeInvoke(buildParameters)
        try unsafe clearDescription.unsafeInvoke(nil)
        return copy
    }

    private func compilerCommand(for target: Target, buildable: NSObject, buildVariant: String,
                                 priorBuild: AnyObject, workspace: AnyObject, source: URL?) async throws -> NativePreviewBuildInputs.CompilerCommand {
        guard let blueprint = try NativeObjCGetters.object(buildable, selector: "blueprint") as? NSObject else {
            throw NativeRuntimeError.unsupportedContract("The linked target has no build settings")
        }
        let (service, serviceType, context) = try await macroEvaluation(workspace: workspace, priorBuild: priorBuild)
        let (parameters, level) = try context(buildable, blueprint)
        let evaluate = try await expressionEvaluator(serviceType)
        let list = try await macroListEvaluator(serviceType)
        let dimensions = ["CURRENT_ARCH": target.architecture, "CURRENT_VARIANT": buildVariant]
        func macroOverrides(_ settings: [String: String]) -> NativePreviewMacroOverrides {
            NativePreviewMacroOverrides(value: dimensions.merging(settings) { _, value in value })
        }
        func expression(_ value: String, _ settings: [String: String] = [:]) async throws -> String {
            try unsafe await evaluate.unsafeInvoke(on: service, value, level, parameters, macroOverrides(settings))
        }
        func flags(_ name: String, _ settings: [String: String] = [:]) async throws -> [String] {
            try unsafe await list.unsafeInvoke(on: service, name, level, parameters, macroOverrides(settings))
        }
        let directory = try await compilerWorkingDirectory { try await expression("$(\($0))") }

        var configuration = NativePreviewBuildInputs.ClangConfiguration()
        // Swift.xcspec passes toolchain options first, then the target's overrides.
        let toolchain = try await flags("SWIFT_TOOLCHAIN_FLAGS")
        let raw = try await flags("OTHER_SWIFT_FLAGS")
        let original = Array(try target.expandedCommand(["swiftc"] + toolchain + raw, in: directory).dropFirst())
        var driver: [String]?
        if original.contains(where: NativePreviewBuildInputs.ClangConfiguration.isOption) {
            // Xcode builds explicit Clang modules for the SDK. Implicit
            // modules use Swift's deployment triple, including project overrides.
            let implicit = try await expression("$(SWIFT_ENABLE_EXPLICIT_MODULES)") == "NO"
            var triple = try await expression("$(SWIFT_TARGET_TRIPLE)")
            if !implicit || triple.isEmpty || triple == "undefined_arch-novendor-noplatform" {
                let version = implicit ? "$(SWIFT_DEPLOYMENT_TARGET)" : "$(SDK_VERSION)"
                triple = try await expression("\(target.architecture)-$(LLVM_TARGET_TRIPLE_VENDOR)-$(SWIFT_PLATFORM_TARGET_PREFIX)"
                    + version + "$(LLVM_TARGET_TRIPLE_SUFFIX)")
            }
            var compiler = try await expression("$(SWIFT_EXEC)")
            if compiler == "swiftc" { compiler = try await expression("$(TOOLCHAIN_DIR)/usr/bin/swiftc") }
            driver = [compiler, "-target", triple]
        }
        // Filter before asking Xcode. Its dependency scan can write importer
        // reports or return the operand of -index-store-path without its flag.
        var filtered = original
        try NativePreviewBuildInputs.removeImporterOutputs(from: &filtered, directory: directory,
            architecture: target.architecture, tracking: &configuration, driver: driver)
        // A static preview links existing objects. Resolve its search paths
        // without creating a preview build description for every archive.
        let sourceFile: URL
        if let source {
            sourceFile = source
        } else {
            let evaluatePaths = try await expressionListEvaluator(serviceType)
            func paths(_ macro: String) async throws -> [String] {
                try unsafe await evaluatePaths.unsafeInvoke(on: service, "$(\(macro))", level, parameters, macroOverrides([:]))
            }
            let frameworks = try await paths("FRAMEWORK_SEARCH_PATHS")
            let system = try await paths("SYSTEM_FRAMEWORK_SEARCH_PATHS")
            // The archive's libtool command already carries LIBRARY_SEARCH_PATHS.
            // Xcode expands recursive framework paths and supplies the driver's
            // final working directory when it constructs the compilation command.
            if (frameworks + system).contains(where: { $0.hasSuffix("/**") })
                || filtered.contains(where: { $0 == "-working-directory" || $0.hasPrefix("-working-directory=") }) {
                guard let file = target.sourceFiles.filter({ $0.pathExtension == "swift" }).min(by: { $0.path < $1.path }) else {
                    throw NativeRuntimeError.unsupportedContract("No Swift compilation command for \(target.buildableName)")
                }
                sourceFile = file
            } else {
                var arguments = frameworks.flatMap { ["-F", $0] }
                arguments += system.flatMap { ["-Fsystem", $0] }
                arguments += filtered
                return .init(arguments: arguments, workingDirectory: directory, responseFileSyntax: .swiftDriver,
                             importerConfiguration: configuration)
            }
        }

        // The cached include tree only covers imports in the saved sources.
        // Request a per-file command that can discover modules without changing the build.
        guard let parametersClass = NSClassFromString("IDEBuildParameters"), let pathClass = NSClassFromString("DVTFilePath") else {
            throw NativeRuntimeError.unsupportedContract("The native build has no preview compilation context")
        }
        let path = try runtime.object(pathClass as AnyObject).resolveAndWait(.objc(.method("filePathForPathString:", as: ((String) -> AnyObject).self)))
        let sourcePath = try unsafe path.unsafeInvoke(sourceFile.path)
        let dictionary = try await runtime.resolve(.swift(.type("Swift.Dictionary", genericArguments: [.type(String.self), .type(parametersClass)])))
        // The concrete Dictionary parameter uses its frozen single-word ABI.
        let valueABIs: [NativeSwiftType: NativeType] = [dictionary: .pointer]
        let initialize = try await dictionary.resolve(
            .swift(.initializer("init(minimumCapacity: Swift.Int) -> [A : B]", as: ((Int) -> NativeSwiftValue).self, valueABIs: valueABIs)))
        let overrides = try unsafe initialize.unsafeInvoke(0)
        guard let config = try NativeObjCGetters.object(priorBuild, selector: "config") as? NSCopying else {
            throw NativeRuntimeError.unsupportedContract("Xcode did not provide a preview build configuration")
        }
        let query = try await serviceType.resolve(
            .swift(.method(
                "generatePreviewInfo(for: __C.IDEBuildOperationConfiguration, blueprint: __C.IDEBlueprint, sourceFilePath: __C.DVTFilePath, thunkVariantSuffix: Swift.String, perTargetOverridingBuildParameters: [Swift.String : __C.IDEBuildParameters]) async throws -> [IDEFoundation.IDEPreviewInfoOutput]",
                as: (@concurrent (AnyObject, AnyObject, AnyObject, String, NativeSwiftValue) async throws -> NativeSwiftValue).self,
                valueABIs: valueABIs)))
        let outputType = try await runtime.resolve(.swift(.type("IDEFoundation.IDEPreviewInfoOutput")))
        let sdk = try await outputType.resolve(.swift(.getter("sdkRoot.getter : Swift.String", as: (() -> String).self)))
        let variant = try await outputType.resolve(.swift(.getter("sdkVariant.getter : Swift.String?", as: (() -> String?).self)))
        let architecture = try await outputType.resolve(.swift(.getter("architecture.getter : Swift.String", as: (() -> String).self)))
        let build = try await outputType.resolve(.swift(.getter("buildVariant.getter : Swift.String", as: (() -> String).self)))
        let command = try await outputType.resolve(.swift(.getter("compileCommandLine.getter : [Swift.String]", as: (() -> [String]).self)))
        func load(_ settings: [String: String]) async throws -> [String] {
            let suffix = "Preview_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
            let configuration = try previewConfiguration(config, overriding: settings)
            let info = try unsafe await query.unsafeInvoke(on: service, configuration, blueprint, sourcePath, suffix, overrides)
            try Task.checkCancellation()
            return try info.withCopy { value -> [String] in
                guard let outputs = value as? [AnyObject] else {
                    throw NativeRuntimeError.unsupportedContract("Native preview compilation information is not an array")
                }
                for output in outputs {
                    if try unsafe sdk.unsafeInvoke(on: output) == target.sdkRoot && variant.unsafeInvoke(on: output) == target.sdkVariant
                        && architecture.unsafeInvoke(on: output) == target.architecture && build.unsafeInvoke(on: output) == buildVariant {
                        return try unsafe command.unsafeInvoke(on: output)
                    }
                }
                throw NativeRuntimeError.unsupportedContract("Xcode did not return compilation settings for the selected target, SDK, architecture and build variant")
            }
        }
        var settings: [String: String] = [:]
        func setting(_ values: [String]) -> String {
            values.map { value in
                "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            }.joined(separator: " ")
        }
        func overrideFlags(_ flags: [String]) {
            if !toolchain.isEmpty { settings["SWIFT_TOOLCHAIN_FLAGS"] = "" }
            settings["OTHER_SWIFT_FLAGS"] = setting(flags)
        }
        if filtered != original { overrideFlags(filtered) }
        if source == nil {
            // The frontend command omits linker flags. Keep them in their
            // original form so the final link can order driver and ld paths
            // together. Xcode appends the effective working directory last.
            var arguments = try await load(settings)
            arguments += filtered
            if let directory { arguments += ["-working-directory", directory.path] }
            return .init(arguments: arguments, workingDirectory: directory, importerConfiguration: configuration)
        }
        var cached: [String] = []
        if try await flags("SWIFT_ENABLE_COMPILE_CACHE").contains("YES") {
            cached = try await load(settings)
        }

        // A project can condition its flags and search paths on the module mode.
        settings["SWIFT_ENABLE_EXPLICIT_MODULES"] = "NO"
        // The driver requires an explicit module build for explicit autolinking.
        let implicitFlags = filtered.filter { $0 != "-explicit-module-build" && $0 != "-explicit-auto-linking" }
        if implicitFlags != filtered { overrideFlags(implicitFlags) }
        let implicit = settings
        for key in ["SWIFT_TOOLCHAIN_FLAGS", "OTHER_SWIFT_FLAGS", "SWIFT_ACTIVE_COMPILATION_CONDITIONS", "SWIFT_INCLUDE_PATHS", "SWIFT_SYSTEM_INCLUDE_PATHS",
                    "HEADER_SEARCH_PATHS", "SYSTEM_HEADER_SEARCH_PATHS", "USER_HEADER_SEARCH_PATHS",
                    "FRAMEWORK_SEARCH_PATHS", "SYSTEM_FRAMEWORK_SEARCH_PATHS", "GCC_PREPROCESSOR_DEFINITIONS"]
            where settings[key] == nil {
            let inputs: [String]
            switch key {
            case "OTHER_SWIFT_FLAGS": inputs = raw
            case "SWIFT_TOOLCHAIN_FLAGS": inputs = toolchain
            default: inputs = try await flags(key)
            }
            if try await flags(key, implicit) != inputs { settings[key] = setting(inputs) }
        }
        for key in ["SWIFT_OBJC_BRIDGING_HEADER", "SWIFT_MODULE_NAME", "SWIFT_VERSION", "SWIFT_DEFAULT_ACTOR_ISOLATION"] {
            let value = try await expression("$(\(key))")
            if try await expression("$(\(key))", implicit) != value { settings[key] = value }
        }
        var arguments = try await load(settings)
        try NativePreviewBuildInputs.restoreSourcePaths(from: cached, in: &arguments)
        return .init(arguments: arguments, workingDirectory: directory, importerConfiguration: configuration)
    }

    @MainActor
    private final class Cancellation {
        private let action: () throws -> Void
        private var failure: (any Error)?

        init(cancel: @escaping () throws -> Void) { action = cancel }

        func cancel() {
            do { try action() }
            catch { failure = error }
        }

        func checkFailure() throws {
            if let failure { throw failure }
        }
    }
}

@inline(never)
package func nativePreviewArray<Element>(_ values: [Any]) throws -> [Element] {
    try values.map { value in
        guard let value = value as? Element else {
            throw NativeRuntimeError.unsupportedContract("Native preview array has an incompatible element")
        }
        return value
    }
}

struct NativePreviewBuildURL: ABIBridgeSwiftValue {
    let value: URL
    static let swiftABIType: NativeType = try! .opaque(named: "Foundation.URL")
}

private struct NativePreviewBuildSources: ABIBridgeSwiftValue {
    let value: Set<URL>
    static let swiftABIType: NativeType = .pointer
}

private struct NativePreviewMacroOverrides: ABIBridgeSwiftValue {
    let value: [String: String]?
    static let swiftABIType: NativeType = .pointer
}

@MainActor
func nativePreviewOwnedValue<Value>(_ value: Value) async throws -> NativeSwiftValue {
    let identity = try await ABIRuntime.shared.resolve(
        .swift(.function("XcodeMCPNativeRuntime.nativePreviewValue<A>(A) -> A", as: ((Value) -> NativeSwiftValue).self, genericArguments: [.type(Value.self)])))
    return try unsafe identity.unsafeInvoke(value)
}

@inline(never)
package func nativePreviewSome<Value>(_ value: Value) -> Value? { value }

@inline(never)
@MainActor
package func nativePreviewExecutorProvider<Executor>(_ object: AnyObject) throws -> (@MainActor () -> Executor?) {
    guard let executor = object as? Executor else {
        throw NativeRuntimeError.unsupportedContract("The native workspace does not conform to the scheme task executor protocol")
    }
    return { executor }
}
