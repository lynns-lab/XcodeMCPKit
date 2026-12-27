import ABIBridge
import Foundation

/// Stages preview products into renderer applications: target selection, framework dependencies, static linking, and bundle assembly.
@MainActor
enum NativePreviewStaging {
    static func executionEnvironment(_ environment: [String: String], in directory: URL) -> [String: String] {
        // Instrumented objects can contain absolute paths to the project's
        // counters. gcov uses a separate runtime from LLVM's raw profiles.
        var environment = environment
        environment["LLVM_PROFILE_FILE"] = "/dev/null"
        environment["GCOV_PREFIX"] = directory.appendingPathComponent("Coverage", isDirectory: true).path
        environment["GCOV_PREFIX_STRIP"] = "0"
        return environment
    }

    static func removeStagedApp(_ app: URL) throws {
        try FileManager.default.removeItem(at: app)
        let products = app.deletingLastPathComponent().appendingPathComponent("Products", isDirectory: true)
        if FileManager.default.fileExists(atPath: products.path) { try FileManager.default.removeItem(at: products) }
    }

    struct Selection {
        var source: NativePreviewBuild.Target
        let host: NativePreviewBuild.Target
        var intermediates: [NativePreviewBuild.Target] = []
        var dependencyTargets: [NativePreviewBuild.Target] = []
        var buildStartedAt: Date?
        var archiveSearchPaths: (@MainActor (NativePreviewBuild.Target) async throws -> [(argument: String, url: URL)])?
    }

    static func selectTarget(_ targets: [NativePreviewBuild.Target], source: URL, platform: NativePreviewPlatform,
                             architecture: String = "arm64", forSnippet: Bool = false) throws -> Selection {
        let sourcePath = source.resolvingSymlinksInPath().path
        guard targets.contains(where: { $0.sourceFiles.contains { $0.resolvingSymlinksInPath().path == sourcePath } }) else {
            throw NativeRuntimeError.invalidRequest("The active scheme did not build \(source.path)")
        }
        let platformTargets = targets.filter {
            $0.architecture == architecture && NativePreviewPlatform(sdkRoot: $0.sdkRoot, sdkVariant: $0.sdkVariant) == platform
        }
        let sources = platformTargets.filter {
            $0.sourceFiles.contains { $0.resolvingSymlinksInPath().path == sourcePath }
        }
        guard !sources.isEmpty else { throw NativePipelineRequired() }
        var selections: [Selection] = []
        for target in sources {
            if let output = target.outputURL, productBundle(containing: output) != nil {
                selections.append(Selection(source: target, host: target))
                continue
            }
            if forSnippet {
                let consumers = try snippetHosts(for: target, in: platformTargets)
                if !consumers.isEmpty {
                    selections += consumers
                    continue
                }
                if let output = target.outputURL, try NativePreviewBinary.isStaticLibrary(at: output, architecture: architecture) {
                    selections.append(Selection(source: target, host: target))
                }
                continue
            }
            let objectPaths = Set(target.objectFiles.map { $0.resolvingSymlinksInPath().path })
            let sourceOutput = target.outputURL
            let frameworkName = sourceOutput?.pathComponents.last(where: { $0.hasSuffix(".framework") })
            let hosts = try platformTargets.filter { candidate in
                guard let output = candidate.outputURL, output != sourceOutput else { return false }
                guard let app = productBundle(containing: output) else { return false }
                if candidate.objectFiles.contains(where: { objectPaths.contains($0.resolvingSymlinksInPath().path) }) { return true }
                guard let sourceOutput else { return false }
                if try (["a", "o", "dylib"].contains(sourceOutput.pathExtension)
                    || (frameworkName != nil && NativePreviewBinary.isStaticArchive(at: sourceOutput, architecture: architecture)))
                    && candidate.linksProduct(at: sourceOutput) { return true }
                guard frameworkName != nil || sourceOutput.pathExtension == "dylib" else { return false }
                let rootLibrary = app.appendingPathComponent(sourceOutput.lastPathComponent)
                if frameworkName == nil, FileManager.default.fileExists(atPath: rootLibrary.path),
                   try NativePreviewBinary.matches(sourceOutput, rootLibrary, architecture: architecture) {
                    return true
                }
                let frameworks = Bundle(url: app)?.privateFrameworksURL ?? app.appendingPathComponent("Frameworks", isDirectory: true)
                guard FileManager.default.fileExists(atPath: frameworks.path) else { return false }
                return try FileManager.default.subpathsOfDirectory(atPath: frameworks.path).contains { subpath in
                    let library = frameworks.appendingPathComponent(subpath)
                    guard library.lastPathComponent == sourceOutput.lastPathComponent,
                          frameworkName.map({ library.pathComponents.contains($0) }) ?? true else { return false }
                    return try NativePreviewBinary.matches(sourceOutput, library, architecture: architecture)
                }
            }
            selections += hosts.map { Selection(source: target, host: $0) }
            if hosts.isEmpty, let sourceOutput,
               try NativePreviewBinary.isStaticLibrary(at: sourceOutput, architecture: architecture)
                || (frameworkBundle(containing: sourceOutput) != nil && NativePreviewBinary.isDynamicLibrary(at: sourceOutput, architecture: architecture)) {
                selections.append(Selection(source: target, host: target))
            }
        }
        var candidates = selections
        let runnable = candidates.filter { $0.host.isRunnable }
        if !runnable.isEmpty { candidates = runnable }
        if forSnippet, candidates.count > 1 {
            throw NativePipelineRequired(reason: "Multiple targets link code from \(source.lastPathComponent). Select a scheme that runs one of them.")
        }
        guard candidates.count == 1 else { throw NativePipelineRequired() }
        return candidates[0]
    }

    // A static product can reach its final executable through other archives
    // and relocatable links. Only rebuild products on an actual input path.
    private static func snippetHosts(for source: NativePreviewBuild.Target, in targets: [NativePreviewBuild.Target]) throws -> [Selection] {
        let product = source.outputURL?.resolvingSymlinksInPath()
        let objects = Set(source.objectFiles.map { $0.resolvingSymlinksInPath() })
        var intermediates: [URL: NativePreviewBuild.Target] = [:]
        var hosts: [NativePreviewBuild.Target] = []
        for target in targets {
            guard let output = target.outputURL?.resolvingSymlinksInPath(), output != product else { continue }
            if productBundle(containing: output) != nil {
                hosts.append(target)
            } else if FileManager.default.fileExists(atPath: output.path) {
                if try NativePreviewBinary.isStaticLibrary(at: output, architecture: source.architecture) {
                    intermediates[output] = target
                } else if let image = try NativePreviewBinary.file(at: output, architecture: source.architecture),
                          [.execute, .dylib, .bundle].contains(image.header.fileType) {
                    hosts.append(target)
                }
            }
        }
        func selection(for host: NativePreviewBuild.Target) throws -> Selection? {
            var merged: [NativePreviewBuild.Target] = []
            var visited: [URL: Bool] = [:]
            @MainActor
            func includesSource(_ target: NativePreviewBuild.Target) throws -> Bool {
                var found = target.objectFiles.contains { objects.contains($0.resolvingSymlinksInPath()) }
                let files: [URL]
                do { files = try target.linkDependencies(includingAutolinks: true).files }
                catch let error as NativePipelineRequired {
                    // An unrelated archive can outlive its link file list. Its
                    // contents still identify the objects libtool merged.
                    guard let product, let output = target.outputURL,
                          try NativePreviewBinary.isStaticArchive(at: output, architecture: source.architecture) else { throw error }
                    let members = try NativePreviewBinary.archiveMemberIndices(at: output, architecture: source.architecture)
                    let merged = try NativePreviewBinary.mergedMembers(in: output, loaded: members, inputs: [product],
                        architecture: source.architecture)
                    if !found, merged.objects.isEmpty, merged.archives.isEmpty { return false }
                    throw error
                }
                for file in files {
                    let input = file.resolvingSymlinksInPath()
                    if input == product || objects.contains(input) { found = true }
                    guard let child = intermediates[input] else { continue }
                    if visited[input] == nil {
                        visited[input] = false
                        if try includesSource(child) {
                            visited[input] = true
                            merged.append(child)
                        }
                    }
                    if visited[input] == true { found = true }
                }
                return found
            }
            guard try includesSource(host) else { return nil }
            return Selection(source: source, host: host, intermediates: merged)
        }
        let runnable = try hosts.filter(\.isRunnable).compactMap(selection)
        if !runnable.isEmpty { return runnable }
        return try hosts.filter { !$0.isRunnable }.compactMap(selection)
    }

    static func productBundle(containing output: URL) -> URL? {
        var url = output.deletingLastPathComponent()
        while url.path != "/" {
            if ["app", "appex"].contains(url.pathExtension) { return url }
            url.deleteLastPathComponent()
        }
        return nil
    }

    static func frameworkBundle(containing output: URL) -> URL? {
        var url = output.deletingLastPathComponent()
        while url.path != "/" {
            if url.pathExtension == "framework" { return url }
            url.deleteLastPathComponent()
        }
        return nil
    }

    static func containingApp(for extensionOutput: URL, targets: [NativePreviewBuild.Target]) throws -> URL? {
        guard let product = productBundle(containing: extensionOutput), product.pathExtension == "appex" else { return nil }
        let relativeBinary = String(extensionOutput.path.dropFirst(product.path.count + 1))
        let candidates = try targets.compactMap { target -> (app: URL, isRunnable: Bool)? in
            guard target.architecture == "arm64", NativePreviewPlatform(sdkRoot: target.sdkRoot, sdkVariant: target.sdkVariant) != nil,
                  let output = target.outputURL, let app = productBundle(containing: output),
                  app.pathExtension == "app" else { return nil }
            let embedded = (Bundle(url: app)?.builtInPlugInsURL ?? app.appendingPathComponent("PlugIns", isDirectory: true))
                .appendingPathComponent(product.lastPathComponent, isDirectory: true)
                .appendingPathComponent(relativeBinary)
            guard FileManager.default.fileExists(atPath: embedded.path),
                  try NativePreviewBinary.matches(extensionOutput, embedded) else { return nil }
            return (app, target.isRunnable)
        }
        guard !candidates.isEmpty else { return nil }
        let runnable = candidates.filter(\.isRunnable)
        let matches = runnable.isEmpty ? candidates : runnable
        guard matches.count == 1 else { throw NativePipelineRequired() }
        return matches[0].app
    }

    static func widgetExtensionIdentifier(_ product: URL) throws -> String? {
        guard product.pathExtension == "appex" else { return nil }
        let info = try bundleInfo(at: product)
        guard (info["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension" else {
            return nil
        }
        return info["CFBundleIdentifier"] as? String
    }

    struct LinkedPreviewImage {
        let url: URL
        let searchPaths: [(framework: Bool, url: URL)]
        let linkInputs: [URL]
    }

    struct FrameworkDependencies {
        struct Relocation {
            let library: String
            let name: String
            let replacement: String
        }
        var products: [URL: String] = [:]
        var relocations: [Relocation] = []
        var rootLibraries: [String] = []
        var sanitizerRuntimes: [URL] = []
    }

    static func frameworkDependencies(for roots: [NativePreviewBuild.Target], targets: [NativePreviewBuild.Target],
                                      platform: NativePreviewPlatform, in products: URL, agentApp: URL? = nil,
                                      sourceProduct: URL? = nil, linkedImages: [URL: LinkedPreviewImage] = [:],
                                      environment: [String: String] = [:], nativeApp: URL? = nil, executable: URL? = nil,
                                      originalExecutableDirectory: URL? = nil) throws -> FrameworkDependencies {
        typealias SearchPath = (framework: Bool, url: URL)
        typealias Library = (output: URL, product: URL, identifier: String, dependencies: [String], rpaths: [String], target: NativePreviewBuild.Target?)
        let architecture = roots.first?.architecture ?? "arm64"
        let rootOutputs = Set(roots.compactMap { $0.outputURL?.resolvingSymlinksInPath() })
        func linkedImage(at output: URL) -> LinkedPreviewImage? {
            linkedImages.values.first { $0.url.resolvingSymlinksInPath() == output.resolvingSymlinksInPath() }
        }
        let nativeImage = roots.compactMap { root in
            root.outputURL.flatMap { linkedImages[$0.resolvingSymlinksInPath()]?.url }
        }.first?.resolvingSymlinksInPath()
        func library(at output: URL, target: NativePreviewBuild.Target? = nil) throws -> Library? {
            let output = output.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard unsafe FileManager.default.fileExists(atPath: output.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
            if output == nativeImage, let image = try NativePreviewBinary.file(at: output, architecture: architecture),
               image.header.fileType == .execute || image.header.fileType == .bundle {
                return (output, output, image.imagePath, image.dependencies.map(\.dylib.name), image.rpaths, target)
            }
            guard let image = try NativePreviewBinary.dynamicLibrary(at: output, architecture: architecture) else { return nil }
            let packageImage = nativeApp == nil && agentApp != nil && target?.isDynamicPackageProduct == true
                && rootOutputs.contains(output)
            let product = packageImage ? output : frameworkBundle(containing: output) ?? output
            return (output, product, image.identifier, image.dependencies, image.rpaths, target)
        }
        func relativePath(from directory: URL, to item: URL) -> String {
            let base = directory.standardizedFileURL.pathComponents
            let target = item.standardizedFileURL.pathComponents
            let shared = zip(base, target).prefix { $0.0 == $0.1 }.count
            return (Array(repeating: "..", count: base.count - shared) + target.dropFirst(shared)).joined(separator: "/")
        }
        let stagedRoot = nativeApp?.resolvingSymlinksInPath().pathComponents
        func runtimeURLs(_ path: String, importer: URL) -> [URL] {
            let prefix = path.prefix { $0 != "/" }
            let base: URL
            if prefix == "@loader_path" {
                base = importer.deletingLastPathComponent()
            } else if prefix == "@executable_path", nativeApp != nil, let output = executable ?? nativeImage {
                base = productBundle(containing: output).map { platform.executableDirectory(in: $0) }
                    ?? output.deletingLastPathComponent()
            } else {
                return path.hasPrefix("/") ? [URL(filePath: path)] : []
            }
            // Staging copies the app, but adjacent products can also be the
            // targets of load commands and run paths in prebuilt libraries.
            var directories = [base]
            if let originalExecutableDirectory, let nativeImage, let stagedRoot,
               base.pathComponents.starts(with: stagedRoot) {
                let relative = relativePath(from: (executable ?? nativeImage).deletingLastPathComponent(), to: base)
                directories.append(originalExecutableDirectory.appendingPathComponent(relative).standardizedFileURL)
            }
            let suffix = String(path.dropFirst(prefix.count).dropFirst())
            return directories.map { suffix.isEmpty ? $0 : $0.appendingPathComponent(suffix) }
        }
        func nativePath(_ url: URL) throws -> String? {
            guard let nativeApp else { return nil }
            var relationship: FileManager.URLRelationship = .other
            try unsafe FileManager.default.getRelationship(&relationship, ofDirectoryAt: nativeApp, toItemAt: url)
            guard relationship == .contains else { return nil }
            return url.resolvingSymlinksInPath().pathComponents
                .dropFirst(nativeApp.resolvingSymlinksInPath().pathComponents.count).joined(separator: "/")
        }
        // Native-preloaded runtimes must keep their original image identity when their clients are relocated.
        let preloaded = Set(environment["DYLD_INSERT_LIBRARIES", default: ""].split(separator: ":")
            .filter { $0.hasPrefix("/") }.map { URL(filePath: String($0)).resolvingSymlinksInPath() })
        let libraries = try targets.compactMap { target -> Library? in
            guard target.architecture == architecture,
                  NativePreviewPlatform(sdkRoot: target.sdkRoot, sdkVariant: target.sdkVariant) == platform,
                  let output = target.outputURL, productBundle(containing: output) == nil else { return nil }
            return try library(at: linkedImages[output.resolvingSymlinksInPath()]?.url ?? output, target: target)
        }
        let rootImages = try roots.compactMap { root -> Library? in
            guard let output = root.outputURL?.resolvingSymlinksInPath() else { return nil }
            return try library(at: linkedImages[output]?.url ?? output, target: root)
        }
        var pending = try rootImages.map { root in
            let executable = nativeApp == nil ? nil : productBundle(containing: root.output).flatMap { Bundle(url: $0)?.executableURL }
            let executablePaths = try executable.flatMap { executable in
                try NativePreviewBinary.file(at: executable, architecture: architecture)?.rpaths.flatMap { runtimeURLs($0, importer: executable) }
            } ?? []
            return (library: root, inheritedPaths: executablePaths, inheritedLinkPaths: [SearchPath]())
        }
        var visited = Set(rootImages.map { $0.output })
        var result = FrameworkDependencies()
        func stagedPath(_ library: Library) throws -> String {
            if let path = try nativePath(library.output) { return path }
            if linkedImage(at: library.output) != nil {
                return relativePath(from: products, to: library.output)
            }
            let product = library.product.resolvingSymlinksInPath()
            let relativeProduct: String
            if product == sourceProduct?.resolvingSymlinksInPath() {
                relativeProduct = product.lastPathComponent
            } else if let path = result.products[product] {
                relativeProduct = path
            } else {
                if nativeApp == nil, let agentApp, library.target?.isDynamicPackageProduct == true,
                   rootOutputs.contains(library.output) {
                    // Native package JIT images keep their dynamic boundary while their classes belong to the agent bundle.
                    let image = platform.executableDirectory(in: agentApp)
                        .appendingPathComponent("XcodeMCPPreviewPackage-\(UUID().uuidString).dylib")
                    relativeProduct = relativePath(from: products, to: image)
                } else {
                    let prefix = nativeApp.map { app in
                        let frameworks = platform.frameworksDirectory(in: app)
                        return frameworks.pathComponents.dropFirst(app.pathComponents.count).joined(separator: "/") + "/PreviewDependencies"
                    } ?? "Dependencies"
                    relativeProduct = "\(prefix)/\(result.products.count)/" + product.lastPathComponent
                }
                result.products[product] = relativeProduct
            }
            return relativeProduct + library.output.path.dropFirst(product.path.count)
        }
        result.rootLibraries = try rootImages.map { try stagedPath($0) }
        while let current = pending.popLast() {
            let runtimePaths = current.library.rpaths.flatMap { runtimeURLs($0, importer: current.library.output) }
                + current.inheritedPaths
            let linkedImage = linkedImage(at: current.library.output)
            let inputs = try linkedImage == nil ? current.library.target?.linkDependencies() : nil
            let searchPaths = (linkedImage?.searchPaths ?? inputs?.searchPaths ?? []) + current.inheritedLinkPaths
            let linkedLibraries = try (linkedImage?.linkInputs ?? inputs?.files ?? []).compactMap { candidate in
                try libraries.first { $0.output.resolvingSymlinksInPath() == candidate.resolvingSymlinksInPath() }
                    ?? library(at: candidate)
            }
            for name in current.library.dependencies {
                let matches = libraries.filter { $0.identifier == name || $0.output.path == name }
                var dependency: Library?
                var resolvedInNativeApp = false
                // dyld can load a different image with the same install name
                // as the one used for linking. Resolve loader paths in order.
                let system = name.hasPrefix("/usr/lib/") || name.hasPrefix("/System/Library/")
                if !system {
                    let candidates = name.hasPrefix("@rpath/")
                        ? runtimePaths.map { $0.appendingPathComponent(String(name.dropFirst("@rpath/".count))) }
                        : runtimeURLs(name, importer: current.library.output)
                    for candidate in candidates {
                        guard var resolved = try library(at: candidate) else { continue }
                        // The original target owns the link command for
                        // dependencies of an embedded or copied image.
                        if let original = try libraries.first(where: { library in
                            try library.identifier == resolved.identifier && library.target != nil &&
                                NativePreviewBinary.matches(library.output, resolved.output, architecture: architecture)
                        }) {
                            resolved.target = original.target
                        }
                        dependency = resolved
                        resolvedInNativeApp = try name.hasPrefix("@") && nativePath(candidate) != nil
                        break
                    }
                }
                if dependency == nil { dependency = matches.first { $0.output.path == name } }
                if dependency == nil {
                    let linked = linkedLibraries.filter { $0.identifier == name || $0.output.path == name }
                    if linked.count == 1 { dependency = linked[0] }
                }
                if dependency == nil, system { continue }
                if dependency == nil, name.hasPrefix("@rpath/") {
                    let relative = String(name.dropFirst("@rpath/".count))
                    let paths = searchPaths.filter { $0.framework == relative.contains(".framework/") }.map(\.url)
                    // Prebuilt inputs have no native target record; their real load commands and linker paths locate them.
                    for directory in paths {
                        let candidate = directory.appendingPathComponent(relative)
                        if let built = libraries.first(where: { $0.output.resolvingSymlinksInPath() == candidate.resolvingSymlinksInPath() }) {
                            dependency = built
                            break
                        }
                        if let resolved = try library(at: candidate) {
                            dependency = resolved
                            break
                        }
                    }
                }
                if dependency == nil, matches.count == 1 { dependency = matches[0] }
                guard let dependency, !preloaded.contains(dependency.output) else { continue }
                let importer = try stagedPath(current.library)
                let target = try stagedPath(dependency)
                let replacement = "@loader_path/" + relativePath(
                    from: products.appendingPathComponent(importer).deletingLastPathComponent(),
                    to: products.appendingPathComponent(target))
                let internalRelative = name.hasPrefix("@loader_path/")
                    && current.library.product.resolvingSymlinksInPath() == dependency.product.resolvingSymlinksInPath()
                if name != replacement && !internalRelative && !resolvedInNativeApp {
                    result.relocations.append(.init(library: importer, name: name,
                        replacement: replacement))
                }
                if visited.insert(dependency.output.resolvingSymlinksInPath()).inserted {
                    let name = dependency.output.lastPathComponent
                    if name.hasPrefix("libclang_rt."), name.hasSuffix("_dynamic.dylib") {
                        result.sanitizerRuntimes.append(products.appendingPathComponent(target).standardizedFileURL)
                    }
                    pending.append((dependency, runtimePaths, searchPaths))
                }
            }
        }
        return result
    }

    static func linkStaticProducts(for roots: [NativePreviewBuild.Target], host: NativePreviewBuild.Target? = nil,
                                   in app: URL, products: URL, platform: NativePreviewPlatform,
                                   process: NativePreviewProcess) async throws -> [URL: LinkedPreviewImage] {
        let staticRoots = try roots.filter { root in
            try root.outputURL.map { try NativePreviewBinary.isStaticLibrary(at: $0) } ?? false
        }
        let staticOutputs = Set(staticRoots.compactMap { $0.outputURL?.resolvingSymlinksInPath() })
        var images: [URL: LinkedPreviewImage] = [:]
        var active: Set<URL> = []
        func link(_ root: NativePreviewBuild.Target) async throws {
            guard let output = root.outputURL?.resolvingSymlinksInPath(), images[output] == nil else { return }
            guard active.insert(output).inserted else {
                throw NativeRuntimeError.unsupportedContract("The static preview roots contain a link dependency cycle at \(root.buildableName)")
            }
            defer { active.remove(output) }
            if staticOutputs.count > 1 {
                for dependency in root.dependencies {
                    if let peer = staticRoots.first(where: { $0.outputURL?.resolvingSymlinksInPath() == dependency.outputURL?.resolvingSymlinksInPath() }) {
                        try await link(peer)
                    }
                }
                let targets = [root] + root.dependencies.filter { dependency in
                    dependency.outputURL.map { !staticOutputs.contains($0.resolvingSymlinksInPath()) } ?? true
                }
                for target in targets {
                    guard let targetOutput = target.outputURL?.resolvingSymlinksInPath(),
                          try NativePreviewBinary.isStaticLibrary(at: targetOutput) else { continue }
                    for input in try target.linkedInputs().files where input.resolvingSymlinksInPath() != targetOutput {
                        if let peer = staticRoots.first(where: { $0.outputURL?.resolvingSymlinksInPath() == input.resolvingSymlinksInPath() }) {
                            try await link(peer)
                        }
                    }
                }
            }
            let packageRoot = host == nil && root.isDynamicPackageProduct
            let directory = packageRoot ? platform.executableDirectory(in: app) : products
            let name = packageRoot ? "XcodeMCPPreviewPackage-\(UUID().uuidString).dylib"
                : staticRoots.count == 1 ? "XcodeMCPPreviewSource.dylib" : "XcodeMCPPreviewSource-\(UUID().uuidString).dylib"
            images[output] = try await linkStaticProduct(root, host: host, in: app, products: products,
                to: directory.appendingPathComponent(name), linkedImages: images, platform: platform, process: process)
        }
        for root in staticRoots { try await link(root) }
        return images
    }

    static func sanitizers(for targets: [NativePreviewBuild.Target], requiredBy diagnostic: String? = nil) -> [String] {
        [(targets.contains(where: \.enableAddressSanitizer), "address", "___asan_"),
         (targets.contains(where: \.enableThreadSanitizer), "thread", "___tsan_"),
         (targets.contains(where: \.enableUndefinedBehaviorSanitizer), "undefined", "___ubsan_")]
            .filter { $0.0 && diagnostic?.contains($0.2) != false }.map(\.1)
    }

    struct StaticLinkInputs {
        var merged: Set<URL> = []
        var searchPaths: [(argument: String, url: URL)] = []
        var files: [URL] = []
        var libraries: [NativePreviewBuild.Target.LinkedLibrary] = []
    }

    // An archive or a relocatable object can carry autolink directives. Preserve
    // its search paths and remaining libraries for the final executable or image.
    static func staticLinkInputs(for targets: [NativePreviewBuild.Target],
                                 linkedImages: [URL: LinkedPreviewImage] = [:]) throws -> StaticLinkInputs {
        let outputs = Set(targets.compactMap { $0.outputURL?.resolvingSymlinksInPath() })
        var result = StaticLinkInputs()
        for target in targets {
            guard let output = target.outputURL else { continue }
            let architecture = target.architecture
            let archive = try NativePreviewBinary.isStaticArchive(at: output, architecture: architecture)
            guard try archive || NativePreviewBinary.isStaticLibrary(at: output, architecture: architecture) else { continue }
            let inputs = try target.linkedInputs()
            result.searchPaths += try target.searchPaths(in: inputs.arguments.map(\.value)) + target.compilerSearchPaths
            for input in inputs.files {
                let path = input.resolvingSymlinksInPath()
                if outputs.contains(path) {
                    guard path != output.resolvingSymlinksInPath() else { continue }
                    // A relocatable link may leave archive members for the final link.
                    let merged = try NativePreviewBinary.isStaticLibrary(at: input, architecture: architecture, includingArchives: archive)
                    if merged { result.merged.insert(path) }
                    continue
                }
                let file = linkedImages[path]?.url ?? input
                var directory: ObjCBool = false
                // libtool also incorporates archives that have no build target.
                if unsafe FileManager.default.fileExists(atPath: file.path, isDirectory: &directory), !directory.boolValue,
                   try file.pathExtension == "tbd" || (!archive && NativePreviewBinary.isStaticArchive(at: file, architecture: architecture))
                    || NativePreviewBinary.isDynamicLibrary(at: file, architecture: architecture) {
                    result.files.append(input)
                }
            }
            for case .library(let library) in inputs.items where library.file == nil {
                result.libraries.append(library)
            }
        }
        return result
    }

    static func linkStaticProduct(_ source: NativePreviewBuild.Target, host: NativePreviewBuild.Target? = nil,
                                    in app: URL, products: URL, to image: URL? = nil,
                                    linkedImages: [URL: LinkedPreviewImage] = [:], platform: NativePreviewPlatform,
                                    process: NativePreviewProcess) async throws -> LinkedPreviewImage {
        guard let output = source.outputURL else {
            throw NativeRuntimeError.unsupportedContract("The static preview target has no linked product")
        }
        let image = image ?? products.appendingPathComponent("XcodeMCPPreviewSource.dylib")
        if let host, host.outputURL?.resolvingSymlinksInPath() != output.resolvingSymlinksInPath() {
            return try await linkStaticProduct(source, host: host, to: image, in: app.deletingLastPathComponent(),
                installName: "@rpath/" + image.lastPathComponent, process: process)
        }
        // A separate image keeps the static source's entry symbol away from the renderer's entry point.
        // Its placement preserves the bundle owner selected for this native root.
        let archive = try NativePreviewBinary.isStaticArchive(at: output)
        let input = app.deletingLastPathComponent().appendingPathComponent(image.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(archive ? "a" : "o")
        try copyReplacingItem(output, to: input)
        let sdk = try await process.xcrun(["--sdk", platform.sdk, "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A Swift input supplies runtime libraries without recompiling the source product.
        let linkSource = app.deletingLastPathComponent().appendingPathComponent("PreviewSource.swift")
        try Data().write(to: linkSource)
        var arguments = ["swiftc", "-emit-library", "-parse-as-library", "-target", platform.triple, "-sdk", sdk,
            linkSource.path, "-lc++"]
        arguments += archive ? ["-Xlinker", "-force_load", "-Xlinker", input.path] : [input.path]
        arguments += [
            "-Xlinker", "-headerpad_max_install_names", "-Xlinker", "-install_name", "-Xlinker",
            "@rpath/" + image.lastPathComponent, "-o", image.path]
        let targets = [source] + source.dependencies.filter { dependency in
            dependency.outputURL.flatMap { linkedImages[$0.resolvingSymlinksInPath()] } == nil
        }
        let runtimes = sanitizers(for: targets)
        if !runtimes.isEmpty { arguments.append("-sanitize=" + runtimes.joined(separator: ",")) }
        let inputs = try staticLinkInputs(for: targets, linkedImages: linkedImages)
        var linked = inputs.merged.union([output.resolvingSymlinksInPath()])
        for dependency in source.dependencies {
            guard let output = dependency.outputURL else {
                throw NativeRuntimeError.unsupportedContract("The preview dependency \(dependency.buildableName) has no linked product")
            }
            guard linked.insert(output.resolvingSymlinksInPath()).inserted else { continue }
            let input = linkedImages[output.resolvingSymlinksInPath()]?.url ?? output
            arguments += try NativePreviewBinary.file(at: input)?.header.fileType == .object
                ? [input.path] : ["-Xlinker", input.path]
        }
        for path in inputs.searchPaths { arguments += [path.argument, path.url.path] }
        for file in inputs.files where linked.insert(file.resolvingSymlinksInPath()).inserted {
            let input = linkedImages[file.resolvingSymlinksInPath()]?.url ?? file
            arguments += ["-Xlinker", input.path]
        }
        for library in inputs.libraries {
            arguments += library.arguments
        }
        try await process.runCompiler(arguments, responseFile: linkSource.appendingPathExtension("rsp"), sdk: platform.sdk)
        // Native debug links can defer code signing to Xcode; this generated copy has its own signing owner.
        _ = try await process.run("/usr/bin/codesign", ["--force", "--sign", "-", image.path])
        if let framework = frameworkBundle(containing: output) {
            let copiedFramework = products.appendingPathComponent(framework.lastPathComponent)
            if FileManager.default.fileExists(atPath: copiedFramework.path) {
                _ = try await process.run("/usr/bin/codesign", ["--force", "--sign", "-", copiedFramework.path])
            }
        }
        let linkedInputs = try source.linkedInputs(in: arguments)
        return LinkedPreviewImage(url: image, searchPaths: linkedInputs.searchPaths, linkInputs: linkedInputs.files)
    }

    private static func linkStaticProduct(_ source: NativePreviewBuild.Target, host: NativePreviewBuild.Target,
                                           to image: URL, in directory: URL, installName: String? = nil,
                                           process: NativePreviewProcess) async throws -> LinkedPreviewImage {
        guard let output = source.outputURL else {
            throw NativeRuntimeError.unsupportedContract("The static preview target has no linked product")
        }
        return try await withLinkFiles(in: directory) { auxiliary in
            let inputs = try host.linkedInputs()
            let linked = try stagedOutput(for: host, inputs: inputs, in: auxiliary, fallback: image)
            let command = try hostedStaticProductCommand(source: source, host: host, inputs: inputs, product: output, image: linked,
                directory: auxiliary.appendingPathComponent("PreviewLink", isDirectory: true), installName: installName)
            try await process.runCompiler(command, responseFile: auxiliary.appendingPathComponent("HostLink.rsp"),
                directory: host.driverDirectory)
            if linked != image { try copyReplacingItem(linked, to: image) }
            _ = try await process.run("/usr/bin/codesign", ["--force", "--sign", "-", image.path])
            let staged = try host.linkedInputs(in: command)
            return LinkedPreviewImage(url: image, searchPaths: staged.searchPaths, linkInputs: staged.files)
        }
    }

    static func prepareNativeExtension(source: NativePreviewBuild.Target, host: NativePreviewBuild.Target,
                                       containingApp: URL, in directory: URL, targets: [NativePreviewBuild.Target],
                                       platform: NativePreviewPlatform, process: NativePreviewProcess) async throws -> URL {
        guard let output = host.outputURL, let product = productBundle(containing: output) else {
            throw NativeRuntimeError.unsupportedContract("The static preview host has no linked product")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = directory.appendingPathComponent(containingApp.lastPathComponent, isDirectory: true)
        try copyReplacingItem(containingApp, to: app)
        let originalEmbedded = (Bundle(url: containingApp)?.builtInPlugInsURL ?? containingApp.appendingPathComponent("PlugIns", isDirectory: true))
            .appendingPathComponent(product.lastPathComponent, isDirectory: true)
        let embedded = app.appendingPathComponent(originalEmbedded.pathComponents.dropFirst(containingApp.pathComponents.count)
            .joined(separator: "/"), isDirectory: true)
        let image = embedded.appendingPathComponent(output.pathComponents.dropFirst(product.pathComponents.count).joined(separator: "/"))
        let linked = try await linkStaticProduct(source, host: host, to: image, in: directory, process: process)
        let dependencies = try frameworkDependencies(for: [source], targets: targets, platform: platform,
            in: app, linkedImages: source.outputURL.map { [$0.resolvingSymlinksInPath(): linked] } ?? [:],
            environment: host.rendererEnvironment, nativeApp: app)
        try copyFrameworkDependencies(dependencies, into: app)
        try await relocateFrameworkDependencies(dependencies, in: app, process: process)
        // Re-sign only the changed owners, preserving each bundle's own entitlements and executable stub.
        for (original, copy) in [(originalEmbedded, embedded), (containingApp, app)] {
            var signing = ["--force", "--sign", "-"]
            if let entitlements = try NativePreviewEntitlements.read(from: original).signed {
                let plist = directory.appendingPathComponent(copy.lastPathComponent + "-entitlements.plist")
                try entitlements.write(to: plist)
                signing += ["--entitlements", plist.path]
            }
            _ = try await process.run("/usr/bin/codesign", signing + [copy.path])
        }
        return app
    }

    static func mergedInputs(of source: NativePreviewBuild.Target, includeArchives: Bool) throws -> [URL] {
        var result: [URL] = []
        for input in try source.linkedInputs().files {
            var isDirectory: ObjCBool = false
            if unsafe FileManager.default.fileExists(atPath: input.path, isDirectory: &isDirectory) {
                guard !isDirectory.boolValue, try NativePreviewBinary.isStaticLibrary(at: input, architecture: source.architecture,
                    includingArchives: includeArchives) else { continue }
            } else if !includeArchives { continue }
            // libtool can include C and generated inputs that Xcode does not
            // list among the Swift objects. Their archive members survive cleanup.
            result.append(input.resolvingSymlinksInPath())
        }
        return result
    }

    static func withLinkFiles<Output>(in directory: URL, operation: @MainActor (URL) async throws -> Output) async throws -> Output {
        // Clang splits -Wl,@path at every comma, even inside a quoted argument.
        guard directory.path.contains(",") else { return try await operation(directory) }
        let temporary = FileManager.default.temporaryDirectory
        let parent = temporary.path.contains(",") ? URL(filePath: "/tmp", directoryHint: .isDirectory) : temporary
        return try await NativePreviewTool.withStagedDirectory(in: parent, operation: operation)
    }

    // swiftc infers the module name of link-time sources from the output
    // basename. Keep it even when the renderer needs a different final name.
    static func stagedOutput(for target: NativePreviewBuild.Target, inputs: NativePreviewBuild.Target.LinkInputs,
                             in directory: URL, fallback: URL) throws -> URL {
        guard inputs.driverArguments.contains(where: \.isSwiftSource), let product = target.outputURL,
              product.lastPathComponent != fallback.lastPathComponent else { return fallback }
        let stage = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        return stage.appendingPathComponent(product.lastPathComponent)
    }

    private static func hostedStaticProductCommand(source: NativePreviewBuild.Target, host: NativePreviewBuild.Target,
                                                   inputs: NativePreviewBuild.Target.LinkInputs,
                                                   product: URL, image: URL, directory: URL, installName: String?) throws -> [String] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let mergesArchives = try NativePreviewBinary.isStaticArchive(at: product)
        // -all_load already includes unreferenced preview registries. A second
        // -force_load would duplicate symbols from an autolinked archive.
        if mergesArchives, inputs.arguments.contains(where: { $0.value == "-all_load" }), try host.linksProduct(at: product) {
            return try stagedLinkCommand(host, arguments: inputs.driverArguments, output: image, directory: directory,
                installName: installName, linkerArguments: ["-headerpad_max_install_names"]) { $0 }
        }
        let input = directory.appendingPathComponent(mergesArchives ? "PreviewSource.a" : product.lastPathComponent)
        try copyReplacingItem(product, to: input)
        var owned = Set((source.objectFiles + [product]).map { $0.resolvingSymlinksInPath() })
        // A relocatable link can leave archive members for the host's final link.
        owned.formUnion(try mergedInputs(of: source, includeArchives: mergesArchives))
        func owns(_ path: String) -> Bool {
            host.url(for: path).map { owned.contains($0.resolvingSymlinksInPath()) } ?? false
        }
        func ownsLibrary(framework: Bool, name: String) -> Bool {
            inputs.items.contains { item in
                guard case .library(let library) = item, library.framework == framework, library.name == name,
                      let file = library.file else { return false }
                return owned.contains(file.resolvingSymlinksInPath())
            }
        }
        let sourceFlags = try source.linkedInputs().arguments.map(\.value)
        return try stagedLinkCommand(host, arguments: inputs.driverArguments, output: image, directory: directory,
            installName: installName, additionalSearchPaths: source.searchPaths(in: sourceFlags) + source.compilerSearchPaths,
            replacement: (input, mergesArchives), linkerArguments: ["-headerpad_max_install_names"],
            excludingLibrary: ownsLibrary) { owns($0) ? nil : $0 }
    }

    // Swift places -Xlinker before -Xclang-linker. Append to the final
    // group so we cannot split an existing option from its operand.
    private static func appendLinkerArguments(_ arguments: [String], to command: inout [String]) {
        let driver = URL(filePath: command[0]).lastPathComponent
        if driver == "ld" || driver == "ld-classic" {
            command += arguments
        } else if NativePreviewBuildInputs.ResponseFileSyntax.driver(command) == .swiftDriver {
            for argument in arguments { command += ["-Xclang-linker", "-Xlinker", "-Xclang-linker", argument] }
        } else {
            for argument in arguments { command += ["-Xlinker", argument] }
        }
    }

    static func swiftModuleCaches(in directory: URL) -> [String] {
        let cache = directory.appendingPathComponent("ModuleCache").path
        return ["-module-cache-path", cache, "-sdk-module-cache-path", cache, "-clang-scanner-module-cache-path", cache]
    }

    // A build phase can remove a -sectcreate input after linking. Its
    // bytes remain in the matching slice of the product that consumed it.
    static func sectionInput(_ path: String, segment: String, name: String, target: NativePreviewBuild.Target,
                             directory: URL) throws -> String {
        guard let input = target.url(for: path), let product = target.outputURL else { return path }
        do {
            _ = try input.checkResourceIsReachable()
            return path
        } catch CocoaError.fileReadNoSuchFile {
            guard let file = try NativePreviewBinary.file(at: product, architecture: target.architecture),
                  let data = try NativePreviewBinary.sections(in: file, at: product, segment: segment, names: [name])[name] else {
                return path
            }
            let copy = directory.appendingPathComponent(UUID().uuidString)
            try data.write(to: copy)
            return copy.path
        }
    }

    // Keep the driver's argument order and redirect its auxiliary outputs and
    // file lists away from Xcode's build directory.
    static func stagedLinkCommand(_ target: NativePreviewBuild.Target, arguments original: [NativePreviewBuild.Target.LinkArgument],
                                  output: URL, directory: URL, installName: String? = nil,
                                  additionalSearchPaths: [(argument: String, url: URL)] = [],
                                  replacement: (file: URL, archive: Bool)? = nil, linkerArguments: [String] = [],
                                  excludingLibrary: (Bool, String) -> Bool = { _, _ in false },
                                  transformFile: (String) -> String?) throws -> [String] {
        guard let executable = original.first?.value else {
            throw NativeRuntimeError.unsupportedContract("The target has no link command")
        }
        // An option and its operand can straddle a complete argument for a
        // different destination. Edit their original slots before re-encoding.
        let swift = NativePreviewBuildInputs.ResponseFileSyntax.driver([executable]) == .swiftDriver
        var staged = original.map(Optional.some)
        struct ObjectSlot {
            let input: Int
            let option: Int?
            let list: (index: Int, offset: Int)?
        }
        var removed: [Int: ObjectSlot] = [:]
        var lists: [(file: URL, entries: [String])] = []
        var remaining: [NativePreviewBuild.Target.LinkDestination: (count: Int, section: [String]?)] = [:]
        var options: [NativePreviewBuild.Target.LinkDestination: Int] = [:]
        var redirectedOutput = false
        var llvm: [NativePreviewBuildInputs.ForwardedArgument] = []
        let suffixes = NativePreviewBuild.Target.imageSuffixes(in: original.map(\.value))
        for index in original.indices.dropFirst() {
            let value = original[index].linkerValue(swift: swift)
            let destination = original[index].destination
            guard destination != .compiler && destination != .clangCompiler else { continue }
            // Swift and Clang pass positional inputs to ld. Values consumed
            // by the driver itself never supply operands to linker options.
            let bare = (destination == .clang || destination == .driver) && !value.hasPrefix("-")
                && options[destination] == nil && remaining[destination] == nil
            func stagedInput(_ path: String, option: Int? = nil, list: (index: Int, offset: Int)? = nil) -> String? {
                var input = path
                if !suffixes.isEmpty, list == nil, let file = target.url(for: path),
                   let variant = NativePreviewBuild.Target.imageVariant(of: file, libraryOption: option != nil, suffixes: suffixes) {
                    input = variant.path
                }
                let file = transformFile(input)
                if file == nil && replacement?.archive == false && removed[index] == nil {
                    removed[index] = ObjectSlot(input: index, option: option, list: list)
                }
                return file == input ? path : file
            }
            let layer: NativePreviewBuild.Target.LinkDestination =
                bare || destination == .clangLinker || destination == .architectureLinker ? .linker : destination
            if var operands = remaining.removeValue(forKey: layer) {
                if operands.count > 1 {
                    operands.section?.append(value)
                    operands.count -= 1
                    remaining[layer] = operands
                } else if let names = operands.section {
                    staged[index]?.value = try sectionInput(value, segment: names[0], name: names[1], target: target, directory: directory)
                }
                continue
            }
            if let start = options.removeValue(forKey: layer) {
                let option = original[start].value
                if option == "-mllvm" {
                    llvm.append((value, [start, index]))
                } else if NativePreviewBuild.Target.linkOutputOptions.contains(option) {
                    // This may be Swift's only input. Clang checks positional
                    // paths for existence before ld sees the output option.
                    let positional = swift && bare && destination == .driver
                    switch option {
                    case "-o":
                        staged[index]?.value = output.path
                        redirectedOutput = true
                    case "-install_name": staged[index]?.value = installName ?? value
                    case "-cache_path_lto", "-cache_dir":
                        // ld may also prune existing files in its cache.
                        let cache = directory.appendingPathComponent("LinkCache-\(start)", isDirectory: true)
                        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                        staged[index]?.value = cache.path
                    default:
                        let file = directory.appendingPathComponent(URL(filePath: value).lastPathComponent)
                        if positional { try Data().write(to: file, options: .withoutOverwriting) }
                        staged[index]?.value = file.path
                    }
                    if bare && !positional { staged[index]?.destination = original[start].destination }
                } else if option == "-filelist" {
                    var entries: [String] = []
                    for path in try target.fileListEntries(value) {
                        if let entry = stagedInput(path, list: (lists.count, entries.count)) { entries.append(entry) }
                    }
                    let copy = directory.appendingPathComponent("PreviewLinkFileList-\(start).txt")
                    lists.append((copy, entries))
                    staged[index]?.value = copy.path
                } else if NativePreviewBuild.Target.fileOptions.contains(option) {
                    if let replacement = stagedInput(value, option: start) { staged[index]?.value = replacement }
                    else { staged[index] = nil; staged[start] = nil }
                } else if excludingLibrary(NativePreviewBuild.Target.frameworkOptions.contains(option), value) {
                    staged[start] = nil
                    staged[index] = nil
                }
            } else if NativePreviewBuild.Target.linkOutputOptions.contains(value) || value == "-filelist" || value == "-mllvm"
                        || NativePreviewBuild.Target.fileOptions.contains(value) || NativePreviewBuild.Target.frameworkOptions.contains(value) {
                options[layer] = index
            } else if let option = NativePreviewBuild.Target.libraryOption(for: value) {
                if value == option { options[layer] = index }
                else if excludingLibrary(false, String(value.dropFirst(option.count))) { staged[index] = nil }
            } else {
                let count = NativePreviewBuild.Target.nonInputOperandCount(for: value)
                if count > 0 {
                    remaining[layer] = (count, value == "-sectcreate" ? [] : nil)
                } else if let replacement = stagedInput(value) { staged[index]?.value = replacement }
                else { staged[index] = nil }
            }
        }
        if let index = options.values.first(where: { NativePreviewBuild.Target.linkOutputOptions.contains(original[$0].value) }) {
            throw NativeRuntimeError.unsupportedContract("Could not identify the output path for \(original[index].value) in \(target.buildableName).")
        }
        guard redirectedOutput || target.outputURL == nil else {
            throw NativeRuntimeError.unsupportedContract("Could not redirect the link output for \(target.buildableName).")
        }
        // Swift, Clang and architecture-specific flags can supply different
        // halves of the same LTO option. ld receives one ordered stream.
        for index in NativePreviewBuildInputs.llvmOutputSlots(in: llvm) { staged[index] = nil }
        // Decide after removing complete option/operand pairs. Use the first
        // slot seen by ld unless Swift would otherwise lose its only input.
        let needsSwiftInput = swift && !staged.contains { $0?.swiftInput != nil }
        var pendingObject = replacement.flatMap { $0.archive ? nil : $0.file }
        if let file = pendingObject,
           let slot = NativePreviewBuild.Target.linkerOrder(original, swift: swift).lazy.compactMap({ removed[$0] }).first(where: { slot in
               !needsSwiftInput || original[slot.input].swiftInput != nil || slot.option.flatMap { original[$0].swiftInput } != nil
           }) {
            if let list = slot.list {
                lists[list.index].entries.insert(file.path, at: list.offset)
            } else {
                if let option = slot.option { staged[option] = original[option] }
                staged[slot.input] = original[slot.input]
                staged[slot.input]?.value = file.path
            }
            pendingObject = nil
        }
        for list in lists {
            try (list.entries.joined(separator: "\n") + "\n").write(to: list.file, atomically: true, encoding: .utf8)
        }
        var scoped: [String] = []
        var scopedAfterSeparator = false
        var swiftInputs: [String] = []
        var pendingLinkerInputs: [String] = []
        func flushLinkerInputs() throws {
            guard !pendingLinkerInputs.isEmpty else { return }
            // Expanding one -Wl argument into many inputs can cause Swift
            // to put linker options into a file list as object filenames.
            let file = directory.appendingPathComponent("SwiftLinkInputs-\(swiftInputs.count).rsp")
            try NativePreviewBuildInputs.writeResponseArguments(pendingLinkerInputs, to: file, syntax: .llvmGNU)
            swiftInputs.append("-Wl,@" + file.path)
            pendingLinkerInputs.removeAll(keepingCapacity: true)
        }
        var result = [executable]
        for index in staged.indices.dropFirst() {
            guard let argument = staged[index] else { continue }
            let value = argument.value
            switch argument.destination {
            case .driver, .compiler:
                if argument.swiftInput == .afterSeparator {
                    try flushLinkerInputs()
                    swiftInputs.append(value)
                } else { result.append(value) }
            case .linker:
                if argument.swiftInput == .afterSeparator { pendingLinkerInputs.append(value) }
                else { result += ["-Xlinker", value] }
            case .clang, .clangCompiler: result += ["-Xclang-linker", value]
            case .clangLinker: result += ["-Xclang-linker", "-Xlinker", "-Xclang-linker", value]
            case .architectureLinker:
                scoped.append(value)
                if argument.swiftInput == .afterSeparator { scopedAfterSeparator = true }
            }
        }
        try flushLinkerInputs()
        if !scoped.isEmpty {
            // Swift puts regular -Xlinker arguments after its object inputs.
            // Keep Clang's selector and protect commas in rewritten paths.
            let response = directory.appendingPathComponent("ArchitectureLink.rsp")
            try NativePreviewBuildInputs.writeResponseArguments(scoped, to: response, syntax: .llvmGNU)
            let flags = ["-Xarch_" + target.architecture, "-Wl,@" + response.path]
            if scopedAfterSeparator { swiftInputs += flags }
            else { result += swift ? flags.flatMap { ["-Xclang-linker", $0] } : flags }
        }
        for path in additionalSearchPaths {
            result += [path.argument == "-L" ? "-L" : "-F", path.url.path]
        }
        if let replacement, replacement.archive {
            if needsSwiftInput { result.append(replacement.file.path) }
            appendLinkerArguments(["-force_load", replacement.file.path], to: &result)
        } else if let pendingObject {
            // With a surviving file list after --, adding a positional input
            // can cause Swift to write forwarded flags into its own file list.
            if swiftInputs.isEmpty { result.append(pendingObject.path) }
            else { appendLinkerArguments([pendingObject.path], to: &result) }
        }
        appendLinkerArguments(linkerArguments, to: &result)
        if original.contains(where: \.isSwiftSource) { result += swiftModuleCaches(in: directory) }
        if !swiftInputs.isEmpty { result += ["--"] + swiftInputs }
        return result
    }

    static func copyFrameworkDependencies(_ dependencies: FrameworkDependencies, into products: URL) throws {
        for (source, path) in dependencies.products {
            let destination = products.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    static func relocateFrameworkDependencies(_ dependencies: FrameworkDependencies, in products: URL,
                                             executable: URL? = nil, entitlements: Data? = nil, process: NativePreviewProcess) async throws {
        var changedFrameworks: Set<URL> = []
        var executableChanged = false
        for path in Set(dependencies.relocations.map(\.library)).sorted() {
            let library = products.appendingPathComponent(path).standardizedFileURL
            let arguments = dependencies.relocations.filter { $0.library == path }.flatMap { ["-change", $0.name, $0.replacement] }
            _ = try await process.xcrun(["install_name_tool"] + arguments + [library.path])
            if library.resolvingSymlinksInPath() == executable?.resolvingSymlinksInPath() {
                executableChanged = true
            } else {
                _ = try await process.run("/usr/bin/codesign", ["--force", "--sign", "-", library.path])
                if let framework = frameworkBundle(containing: library) { changedFrameworks.insert(framework) }
            }
        }
        // Nested dylibs can be sealed framework resources; refresh their owning bundle after re-signing the changed code.
        for framework in changedFrameworks.sorted(by: { $0.path.count > $1.path.count }) {
            _ = try await process.run("/usr/bin/codesign", ["--force", "--sign", "-", framework.path])
        }
        if let executable, executableChanged || entitlements != nil {
            try await signNestedCode(in: products, excluding: executable, process: process)
            let directory = (productBundle(containing: executable) ?? executable).deletingLastPathComponent()
            let signing = try signingArguments(entitlements: entitlements, in: directory)
            _ = try await process.run("/usr/bin/codesign", signing + [executable.path])
        }
    }

    static func signingArguments(entitlements: Data?, in directory: URL) throws -> [String] {
        var signing = ["--force", "--sign", "-"]
        if let entitlements {
            let plist = directory.appendingPathComponent("signed-entitlements.plist")
            try entitlements.write(to: plist)
            signing += ["--entitlements", plist.path]
        }
        return signing
    }

    static func signRenderer(in app: URL, product: URL, platform: NativePreviewPlatform, signing: [String],
                             process: NativePreviewProcess) async throws {
        if !platform.isSimulator {
            let directory = platform.executableDirectory(in: app)
            let renderer = directory.appendingPathComponent("XcodeMCPPreviewRenderer")
            // The copied launcher can still seal the original Info.plist.
            // prepareApp changed CFBundleExecutable to point to the renderer.
            let launcher = Bundle(url: product)?.executableURL.map { directory.appendingPathComponent($0.lastPathComponent) }
            try await signNestedCode(in: app, excluding: renderer, previousLauncher: launcher, process: process)
        }
        _ = try await process.run("/usr/bin/codesign", signing + [app.path])
    }

    // Signing an executable inside Contents/MacOS seals the other code in
    // the staged bundle too. Sign missing slices before sealing their owner.
    private static func signNestedCode(in app: URL, excluding executable: URL, previousLauncher: URL? = nil,
                                       process: NativePreviewProcess) async throws {
        let contents = app.appendingPathComponent("Contents")
        guard executable.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == contents.standardizedFileURL.path else { return }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isExecutableKey]
        func visit(_ directory: URL) async throws {
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
                let values = try url.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true { continue }
                if values.isDirectory == true {
                    if url.lastPathComponent != "Resources" { try await visit(url) }
                    continue
                }
                guard values.isRegularFile == true, values.isExecutable == true || url.pathExtension == "dylib",
                      url.standardizedFileURL.path != executable.standardizedFileURL.path,
                      let image = try NativePreviewBinary.file(at: url) ?? NativePreviewBinary.file(at: url, architecture: "x86_64"),
                      [.execute, .dylib, .bundle].contains(image.header.fileType),
                      try NativePreviewEntitlements.needsSigning(url,
                          infoPlistChanged: url.standardizedFileURL.path == previousLauncher?.standardizedFileURL.path) else { continue }
                _ = try await process.run("/usr/bin/codesign", ["--force", "--sign", "-",
                    "--preserve-metadata=identifier,entitlements,flags", url.path])
            }
        }
        try await visit(contents)
    }

    @discardableResult
    static func prepareApp(product: URL, sourceProduct: URL? = nil, helper: URL, app: URL, containingApp: URL? = nil,
                           platform: NativePreviewPlatform = .iOS, clientIdentifier: String? = nil,
                           staticProduct: Bool = false, resourceURLs: [URL] = []) throws -> URL {
        let frameworks = platform.frameworksDirectory(in: app)
        let products: URL
        if let sourceProduct, staticProduct {
            products = app.deletingLastPathComponent().appendingPathComponent("Products", isDirectory: true)
                .appendingPathComponent(sourceProduct.deletingLastPathComponent().lastPathComponent, isDirectory: true)
        } else { products = frameworks }
        try FileManager.default.copyItem(at: product, to: app)
        let original = try bundleInfo(at: app)
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        if let sourceProduct, sourceProduct.pathExtension == "framework" {
            try FileManager.default.copyItem(at: sourceProduct, to: products.appendingPathComponent(sourceProduct.lastPathComponent))
        }
        for resource in resourceURLs {
            try FileManager.default.copyItem(at: resource, to: products.appendingPathComponent(resource.lastPathComponent))
        }
        let executable = helper.appendingPathComponent("XcodeMCPPreviewRenderer")
        try copyReplacingItem(executable, to: platform.executableDirectory(in: app).appendingPathComponent("XcodeMCPPreviewRenderer"))
        var info = Self.rendererInfo(original, platform: platform)
        // The client coexists with the original extension registration.
        if let clientIdentifier { info["CFBundleIdentifier"] = clientIdentifier }
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: platform.infoURL(in: app))
        try FileManager.default.createDirectory(at: platform.resourcesDirectory(in: app), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: frameworks, withIntermediateDirectories: true)
        if let shared = containingApp.map({ platform.frameworksDirectory(in: $0) }),
           FileManager.default.fileExists(atPath: shared.path) {
            // Extensions search their own Frameworks before their containing app's.
            for item in try FileManager.default.contentsOfDirectory(at: shared, includingPropertiesForKeys: nil) {
                let destination = frameworks.appendingPathComponent(item.lastPathComponent)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.copyItem(at: item, to: destination)
                }
            }
        }
        try copyContents(helper.appendingPathComponent("Frameworks"), to: frameworks)
        return products
    }

    static func appName(product: URL, containingApp: URL?, localization: String?) throws -> String {
        let owner = containingApp ?? product
        guard let bundle = Bundle(url: owner) else { throw NativePipelineRequired() }
        if let localization {
            let info = bundle.infoDictionary ?? [:]
            let key = info["CFBundleDisplayName"] is String ? "CFBundleDisplayName" : "CFBundleName"
            guard let name = info[key] as? String else { return "" }
            return bundle.localizedString(forKey: key, value: name, table: "InfoPlist",
                localizations: [Locale.Language(identifier: localization)])
        }
        return bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? ""
    }

    static func rendererInfo(_ original: [String: Any], platform: NativePreviewPlatform = .iOS) -> [String: Any] {
        let startupKeys = ["CFBundleExecutable", "CFBundlePackageType", "NSPrincipalClass", "UIMainStoryboardFile",
                           "UIApplicationSceneManifest", "NSExtension", "NSMainNibFile", "NSMainStoryboardFile",
                           "UISupportedInterfaceOrientations"]
        // Bundle lookup gives platform/device-qualified keys precedence over base keys.
        var info = original.filter { key, _ in
            !startupKeys.contains { key == $0 || key.hasPrefix($0 + "-") || key.hasPrefix($0 + "~") }
        }
        info["CFBundleExecutable"] = "XcodeMCPPreviewRenderer"
        info["CFBundlePackageType"] = "APPL"
        let minimumKey = platform.isSimulator ? "MinimumOSVersion" : "LSMinimumSystemVersion"
        if (info[minimumKey] as? String ?? "").compare(platform.minimumVersion, options: .numeric) == .orderedAscending {
            info[minimumKey] = platform.minimumVersion
        }
        if platform != .macOS && platform != .watchOS {
            info["UISupportedInterfaceOrientations"] = ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationPortraitUpsideDown",
                                                        "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"]
            info["UIApplicationSceneManifest"] = ["UIApplicationSupportsMultipleScenes": false,
            "UISceneConfigurations": ["UIWindowSceneSessionRoleApplication": [["UISceneConfigurationName": "Preview", "UISceneDelegateClassName": "XcodeMCPPreviewRenderer.PreviewRendererScene"]]]]
        }
        if platform == .macOS { info["NSPrincipalClass"] = "NSApplication" }
        if platform == .watchOS {
            info["WKApplication"] = true
            info["WKWatchOnly"] = true
            info["WKRunsIndependentlyOfCompanionApp"] = nil
            info["WKCompanionAppBundleIdentifier"] = nil
        }
        return info
    }

    private static func copyContents(_ source: URL, to destination: URL) throws {
        for item in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            try copyReplacingItem(item, to: destination.appendingPathComponent(item.lastPathComponent))
        }
    }

    private static func copyReplacingItem(_ source: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.copyItem(at: source, to: destination)
    }

    static func previewLibraries(in app: URL, platform: NativePreviewPlatform) throws -> [URL] {
        let libraries = try FileManager.default.contentsOfDirectory(at: platform.executableDirectory(in: app), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".debug.dylib") }
        guard !libraries.isEmpty else { throw NativePipelineRequired() }
        return libraries
    }

    static func programLibraries(previewLibraries: [URL], output: URL) throws -> [URL] {
        try previewLibraries.filter { try NativePreviewBinary.matches(output, $0) }
    }

    static func registryLibraries(in app: URL, previewLibraries: [URL], products: URL? = nil) throws -> [URL] {
        var libraries = previewLibraries
        libraries += try FileManager.default.contentsOfDirectory(at: Bundle(url: app)?.executableURL?.deletingLastPathComponent() ?? app, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "dylib" }
        let frameworks = Bundle(url: app)?.privateFrameworksURL ?? app.appendingPathComponent("Frameworks", isDirectory: true)
        for directory in Set([frameworks] + (products.map { [$0] } ?? [])) {
            for subpath in try FileManager.default.subpathsOfDirectory(atPath: directory.path) {
                let item = directory.appendingPathComponent(subpath)
                if item.pathExtension == "framework" {
                    // Static frameworks keep their resources here, but their code lives in a linked image.
                    if let executable = Bundle(url: item)?.executableURL, try !NativePreviewBinary.isStaticLibrary(at: executable) {
                        libraries.append(executable)
                    }
                } else if item.pathExtension == "dylib" {
                    libraries.append(item)
                }
            }
        }
        return Array(Set(libraries.map { $0.resolvingSymlinksInPath() })).sorted { $0.path < $1.path }
    }

    static func libraryPaths(in app: URL, previewLibraries: [URL], registryLibraries: [URL], sourceOutput: URL?,
                             products: URL? = nil) throws -> [String] {
        var libraries = previewLibraries
        if let sourceOutput, Self.productBundle(containing: sourceOutput) == nil {
            let frameworkName = sourceOutput.pathComponents.last(where: { $0.hasSuffix(".framework") })
            if frameworkName != nil || sourceOutput.pathExtension == "dylib",
               try !NativePreviewBinary.isStaticArchive(at: sourceOutput) {
                guard let sourceLibrary = try registryLibraries.first(where: { library in
                    guard library.lastPathComponent == sourceOutput.lastPathComponent,
                          frameworkName.map({ library.pathComponents.contains($0) }) ?? true else { return false }
                    return try NativePreviewBinary.matches(sourceOutput, library)
                }) else { throw NativePipelineRequired() }
                libraries.append(sourceLibrary)
            }
        }
        let root = app.resolvingSymlinksInPath()
        let products = products?.resolvingSymlinksInPath()
        var paths: [String] = []
        for library in libraries {
            let library = library.resolvingSymlinksInPath()
            var relationship: FileManager.URLRelationship = .other
            try unsafe FileManager.default.getRelationship(&relationship, ofDirectoryAt: root, toItemAt: library)
            let relative: String
            if relationship == .contains {
                relative = String(library.path.dropFirst(root.path.count + 1))
            } else if let products {
                try unsafe FileManager.default.getRelationship(&relationship, ofDirectoryAt: products, toItemAt: library)
                guard relationship == .contains else { throw NativePipelineRequired() }
                let operation = root.deletingLastPathComponent()
                try unsafe FileManager.default.getRelationship(&relationship, ofDirectoryAt: operation, toItemAt: library)
                guard relationship == .contains else { throw NativePipelineRequired() }
                relative = "../" + library.path.dropFirst(operation.path.count + 1)
            } else { throw NativePipelineRequired() }
            if !paths.contains(relative) { paths.append(relative) }
        }
        return paths
    }

    static func registryNames(in symbols: String) -> [String] {
        Set(symbols.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let symbol = String(line)
            // Names may use mangling substitutions. The renderer checks PreviewRegistry conformance.
            guard symbol.hasPrefix("_$s"), symbol.hasSuffix("VMn"), symbol.contains("fMu_") else { return nil }
            return String(symbol.dropFirst(3).dropLast(2))
        }).sorted()
    }

    static func programRootNames(in symbols: String) -> [String] {
        let suffix = "5$mainyyFZ"
        return Set(symbols.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let symbol = String(line)
            // The renderer checks Widget/WidgetBundle conformance before initializing the program root.
            guard symbol.hasPrefix("_$s"), symbol.hasSuffix(suffix) else { return nil }
            return String(symbol.dropFirst(3).dropLast(suffix.count))
        }).sorted()
    }

    static func bundleInfo(at bundle: URL) throws -> [String: Any] {
        let rootInfo = bundle.appendingPathComponent("Info.plist")
        let infoURL = FileManager.default.fileExists(atPath: rootInfo.path) ? rootInfo : bundle.appendingPathComponent("Contents/Info.plist")
        let data = try Data(contentsOf: infoURL)
        guard let info = try unsafe PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw NativeRuntimeError.unsupportedContract("The built preview product has an unsupported Info.plist")
        }
        return info
    }
}
