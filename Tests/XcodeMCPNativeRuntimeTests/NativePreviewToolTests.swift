import Foundation
import Testing
import XcodeMCPWire
@testable import XcodeMCPNativeRuntime

@Suite
@MainActor
struct NativePreviewToolTests {
    private func previewInstallation() async throws -> NativeXcodeInstallation {
        let developer = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return try NativeXcodeInstallation(developerDirectory: URL(filePath: developer))
    }

    @Test func snippetUsesTheSelectedFileWithoutRunningTheAppOrOverwritingItsProducts() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Snippet \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("App.swift")
        let original = """
        fileprivate func value() async -> Int { 42 }
        @main struct App {
            static func main() { print("app entry point") }
        }
        """
        try original.write(to: source, atomically: true, encoding: .utf8)
        let object = root.appendingPathComponent("App.o")
        let product = root.appendingPathComponent("App")
        for file in [object, product] { try Data("original".utf8).write(to: file) }

        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let compiler = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "swift-frontend"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let target = NativePreviewBuild.Target(moduleName: "App", buildableName: "App", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: ["clang", object.path, "-o", product.path],
            linkerWorkingDirectory: root.path, objects: [(object, [source])], debugDylibEnabled: false, isRunnable: true,
            compilerCommand: .init(arguments: [compiler, "-frontend", "-c", "-parse-as-library", "-module-name", "App",
                "-primary-file", source.path, "-target", NativePreviewPlatform.macOS.triple, "-sdk", sdk, "-o", object.path],
                workingDirectory: root))
        let snippet = NativeCodeSnippet(workspaceIdentifier: "workspace", sourceFilePath: source.lastPathComponent,
            codeSnippet: "print(await value())", purpose: "Read a file-private value", timeout: nil)
        let installation = try await previewInstallation()
        let output = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
            let process = NativePreviewProcess(installation: installation, artifacts: directory)
            let program = try await snippet.build(source: source, selection: .init(source: target, host: target),
                platform: .macOS, directory: directory, session: NativePreviewSession(directory: root, artifactsRoot: root),
                process: process)
            return try await process.run(program.executable.path, [], environment: program.environment, directory: directory)
        }
        #expect(output == "42\n")
        #expect(try String(contentsOf: source, encoding: .utf8) == original)
        for file in [object, product] { #expect(try Data(contentsOf: file) == Data("original".utf8)) }
    }

    @Test func previewResultMatchesTheAdvertisedOutputContract() {
        let result: JSONValue = .object([
            "previewSnapshotPath": .string("/preview.png"),
            "displayName": .string("Preview"), "errors": .array([]),
            "supportedLocalizations": .array([.string("en")]),
            "availableRenderDestinations": .array([.object(["identifier": .string("mac")])]),
            "supportedCanvasControlOverrides": .object(["groupItems": .array([])]),
            "supportedPreviewVariantOverrides": .object(["Color Scheme": .array([.string("Dark")])]),
        ])
        let current: JSONValue = .object(["properties": .object(["snapshot": .object([:])])])
        #expect(NativePreviewTool.formatResult(result, outputSchema: current) == .object([
            "snapshot": .object(["path": .string("/preview.png")]),
            "displayName": .string("Preview"), "errors": .array([]),
            "supportedOverrides": .object([
                "localizations": .array([.string("en")]),
                "renderDestinations": .array([.object(["identifier": .string("mac")])]),
                "canvasControls": .object(["groupItems": .array([])]),
                "previewVariants": .object(["Color Scheme": .array([.string("Dark")])]),
            ]),
        ]))
        #expect(NativePreviewTool.formatResult(result, outputSchema: .object([
            "properties": .object(["previewSnapshotPath": .object([:])]),
        ])) == result)
        #expect(NativePreviewTool.formatResult(result, outputSchema: nil) == result)
    }

    @Test func decodedDefaultsAndExplicitValuesDoNotRequireNativeGetters() throws {
        struct StoredDefault<Value> { var wrappedValue: Value }
        let fields: [String: Any] = [
            "_previewDefinitionIndexInFile": StoredDefault(wrappedValue: 7),
            "_previewVariantOverrides": StoredDefault(wrappedValue: ["Orientation": "Landscape"]),
            "_timeout": StoredDefault(wrappedValue: 123),
        ]
        let index: Int = try NativePreviewTool.decodedProperty("previewDefinitionIndexInFile", in: fields)
        let variants: [String: String] = try NativePreviewTool.decodedProperty("previewVariantOverrides", in: fields)
        let timeout: Int = try NativePreviewTool.decodedProperty("timeout", in: fields)
        #expect(index == 7)
        #expect(variants == ["Orientation": "Landscape"])
        #expect(timeout == 123)
        let defaults: [String: Any] = ["_index": StoredDefault(wrappedValue: 0),
                                       "_variants": StoredDefault(wrappedValue: [String: String]())]
        let first: Int = try NativePreviewTool.decodedProperty("index", in: defaults)
        let empty: [String: String] = try NativePreviewTool.decodedProperty("variants", in: defaults)
        #expect(first == 0)
        #expect(empty.isEmpty)
    }

    @Test func unsupportedDecodedStorageFallsBackInsteadOfGuessingDefaults() throws {
        #expect(throws: NativeRuntimeError.self) {
            let _: Int = try NativePreviewTool.decodedProperty("timeout", in: [:])
        }
        #expect(throws: NativeRuntimeError.self) {
            let _: Int = try NativePreviewTool.decodedProperty("timeout", in: ["_timeout": "invalid"])
        }
        let plain: Int = try NativePreviewTool.decodedProperty("timeout", in: ["timeout": 80])
        #expect(plain == 80)
    }

    @Test(arguments: [NativePreviewPlatform.iOS, .catalyst])
    func sharedSourceUsesTheSelectedDestinationPlatform(platform: NativePreviewPlatform) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("SharedView.swift")
        let targets = [NativePreviewPlatform.watchOS, .macOS, .iOS, .catalyst].map { candidate -> NativePreviewBuild.Target in
            let output = root.appendingPathComponent("\(candidate.rawValue).app/Preview.debug.dylib")
            let sdkVariant: String? = candidate == .catalyst ? "iosmac" : nil
            let isRunnable = candidate == .watchOS || candidate == .macOS
            return NativePreviewBuild.Target(moduleName: candidate.rawValue, buildableName: "\(candidate.rawValue).app",
                sdkRoot: candidate.sdk, sdkVariant: sdkVariant, architecture: "arm64",
                linkCommandLine: ["-o", output.path],
                linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])], debugDylibEnabled: true,
                isRunnable: isRunnable)
        }
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: platform)
        #expect(selected.source.moduleName == platform.rawValue)
        #expect(selected.host.moduleName == platform.rawValue)
    }

    @Test func watchOnlySourceRequiresNativePipelineForAnIPhoneDestination() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("WatchView.swift")
        let watch = NativePreviewBuild.Target(moduleName: "Watch", buildableName: "Watch.app", sdkRoot: "watchsimulator",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", root.appendingPathComponent("Watch.app/Watch.debug.dylib").path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: true, isRunnable: true)
        #expect(throws: NativePipelineRequired.self) {
            try NativePreviewStaging.selectTarget([watch], source: source, platform: .iOS)
        }
    }

    @Test(arguments: [true, false])
    func sharedSourceUsesRunnableHost(sharedLibrary: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("SharedView.swift")
        let library = root.appendingPathComponent("SharedPreview.o")
        let hosts = ["FirstApp", "RunnableApp"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path]
                    + (sharedLibrary ? [library.path] : []),
                linkerWorkingDirectory: nil, objects: sharedLibrary ? [] : [(source.appendingPathExtension("o"), Set([source]))],
                debugDylibEnabled: true, isRunnable: name == "RunnableApp")
        }
        let targets = hosts + (sharedLibrary ? [NativePreviewBuild.Target(moduleName: "SharedPreview",
            buildableName: "SharedPreview.o", sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["-o", library.path], linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)] : [])
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        #expect(selected.host.moduleName == "RunnableApp")
        #expect(selected.source.moduleName == (sharedLibrary ? "SharedPreview" : "RunnableApp"))
    }

    @Test func stagesMacProductInItsContentsLayout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let product = root.appendingPathComponent("Original.app")
        let helper = root.appendingPathComponent("Helper")
        let app = root.appendingPathComponent("Preview.app")
        for directory in [product.appendingPathComponent("Contents/MacOS"), product.appendingPathComponent("Contents/Resources"),
                          product.appendingPathComponent("Contents/Frameworks"), helper.appendingPathComponent("Frameworks")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let original: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap.MacFixture", "CFBundleExecutable": "Original",
            "CFBundlePackageType": "APPL", "NSMainStoryboardFile": "Original", "LSMinimumSystemVersion": "15.0"]
        try PropertyListSerialization.data(fromPropertyList: original, format: .binary, options: 0)
            .write(to: product.appendingPathComponent("Contents/Info.plist"))
        try Data("original".utf8).write(to: product.appendingPathComponent("Contents/MacOS/Original"))
        try Data("resource".utf8).write(to: product.appendingPathComponent("Contents/Resources/Marker.txt"))
        try Data("renderer".utf8).write(to: helper.appendingPathComponent("XcodeMCPPreviewRenderer"))
        try Data("library".utf8).write(to: helper.appendingPathComponent("Frameworks/libPreview.dylib"))
        try NativePreviewStaging.prepareApp(product: product, helper: helper, app: app, platform: .macOS)
        let info = try #require(Bundle(url: app)?.infoDictionary)
        #expect(info["CFBundleIdentifier"] as? String == "dev.lynnswap.MacFixture")
        #expect(info["NSMainStoryboardFile"] == nil)
        #expect(info["UIApplicationSceneManifest"] == nil)
        #expect(info["LSMinimumSystemVersion"] as? String == "15.4")
        #expect(try Data(contentsOf: app.appendingPathComponent("Contents/MacOS/XcodeMCPPreviewRenderer")) == Data("renderer".utf8))
        #expect(try Data(contentsOf: app.appendingPathComponent("Contents/Frameworks/libPreview.dylib")) == Data("library".utf8))
        #expect(try Data(contentsOf: app.appendingPathComponent("Contents/Resources/Marker.txt")) == Data("resource".utf8))
    }

    @Test func watchRendererRunsWithoutACompanionApp() {
        let original: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap.WatchFixture",
            "WKCompanionAppBundleIdentifier": "dev.lynnswap.Companion", "WKRunsIndependentlyOfCompanionApp": true]
        let info = NativePreviewStaging.rendererInfo(original, platform: .watchOS)
        #expect(info["MinimumOSVersion"] as? String == "11.4")
        #expect(NativePreviewPlatform.watchOS.triple == "arm64-apple-watchos11.4-simulator")
        #expect(info["WKApplication"] as? Bool == true)
        #expect(info["WKWatchOnly"] as? Bool == true)
        #expect(info["WKCompanionAppBundleIdentifier"] == nil)
        #expect(info["WKRunsIndependentlyOfCompanionApp"] == nil)
        #expect(info["CFBundleIdentifier"] as? String == "dev.lynnswap.WatchFixture")
    }

    @Test func ambiguousHostsRequireNativePipeline() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("SharedView.swift")
        let targets = ["FirstApp", "SecondApp"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
                debugDylibEnabled: true, isRunnable: false)
        }
        #expect(throws: NativePipelineRequired.self) {
            try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        }
    }

    @Test func sharedLibraryVariantsUseSupportedArchitecture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("PackageView.swift")
        let product = root.appendingPathComponent("FixturePackage.o")
        let targets = ["arm64", "x86_64"].flatMap { architecture in
            [NativePreviewBuild.Target(moduleName: "FixturePackage", buildableName: "FixturePackage.o",
                sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: architecture,
                linkCommandLine: ["-o", product.path], linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
                debugDylibEnabled: false, isRunnable: false),
             NativePreviewBuild.Target(moduleName: "FixtureHost", buildableName: "FixtureHost.app",
                sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: architecture,
                linkCommandLine: ["-o", root.appendingPathComponent("FixtureHost.app/FixtureHost.debug.dylib").path, product.path],
                linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: true)]
        }
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        #expect(selected.source.architecture == "arm64")
        #expect(selected.host.architecture == "arm64")
        let index = try NativePreviewBuild.snippetTargetIndex(in: targets, source: source, platform: .iOS, architecture: "arm64")
        #expect(targets[index].architecture == "arm64")
        let intel = try NativePreviewBuild.snippetTargetIndex(in: targets, source: source, platform: .iOS, architecture: "x86_64")
        let pair = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS, architecture: targets[intel].architecture)
        #expect(pair.source.architecture == "x86_64")
        #expect(pair.host.architecture == "x86_64")
        #expect(throws: NativePipelineRequired.self) {
            try NativePreviewBuild.snippetTargetIndex(in: targets + targets, source: source, platform: .iOS, architecture: "arm64")
        }
        #expect(throws: NativePipelineRequired.self) {
            try NativePreviewStaging.selectTarget(targets.filter { $0.architecture == "x86_64" }, source: source, platform: .iOS)
        }
    }

    @Test(arguments: [true, false])
    func dylibSourceUsesLinkedOrEmbeddedAppHost(embedded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FeaturePreview.swift")
        let dylib = root.appendingPathComponent("libFeature.dylib")
        try await compilePreviewLibrary(at: dylib)
        let hosts = ["Unrelated", "Linked"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path]
                    + (!embedded && name == "Linked" ? [dylib.path] : []),
                linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: false)
        }
        let feature = NativePreviewBuild.Target(moduleName: "Feature", buildableName: "libFeature.dylib",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", dylib.path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        if embedded {
            let binary = root.appendingPathComponent("Linked.app/Frameworks/libFeature.dylib")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: dylib, to: binary)
        }
        let selected = try NativePreviewStaging.selectTarget(hosts + [feature], source: source, platform: .iOS)
        #expect(selected.host.outputURL == hosts[1].outputURL)
        #expect(selected.source.outputURL == feature.outputURL)
        #expect(selected.source.moduleName == feature.moduleName)
    }

    @Test(arguments: [true, false])
    func frameworkHostPrefersOnlyMatchingEmbeddedBinary(embedded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FrameworkView.swift")
        let frameworkBinary = root.appendingPathComponent("FixtureKit.framework/FixtureKit")
        try await compilePreviewLibrary(at: frameworkBinary)
        try await compilePreviewLibrary(at: root.appendingPathComponent("Unrelated.app/Frameworks/FixtureKit.framework/FixtureKit"), value: 1)
        let hosts = ["Unrelated", "Linked"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: name == "Unrelated")
        }
        let framework = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", frameworkBinary.path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        if embedded {
            let binary = root.appendingPathComponent("Linked.app/Frameworks/FixtureKit.framework/FixtureKit")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: frameworkBinary, to: binary)
        }
        let selected = try NativePreviewStaging.selectTarget(hosts + [framework], source: source, platform: .iOS)
        #expect(selected.host.outputURL == (embedded ? hosts[1].outputURL : framework.outputURL))
        #expect(selected.source.outputURL == framework.outputURL)
        #expect(selected.source.moduleName == framework.moduleName)
    }

    @Test(arguments: [true, false])
    func staticSourceUsesLinkedAppHost(linksObjects: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("PackageView.swift")
        let object = root.appendingPathComponent("PackageView.o")
        let archive = root.appendingPathComponent("FixturePackage.a")
        let hosts = ["Unrelated", "Linked"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path]
                    + (!linksObjects && name == "Linked" ? [archive.path] : []),
                linkerWorkingDirectory: nil, objects: linksObjects && name == "Linked" ? [(object, Set<URL>())] : [],
                debugDylibEnabled: true, isRunnable: false)
        }
        let package = NativePreviewBuild.Target(moduleName: "FixturePackage", buildableName: "FixturePackage.a",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["-o", archive.path],
            linkerWorkingDirectory: nil, objects: [(object, [source])], debugDylibEnabled: false, isRunnable: false)
        let selected = try NativePreviewStaging.selectTarget(hosts + [package], source: source, platform: .iOS)
        #expect(selected.host.outputURL == hosts[1].outputURL)
        #expect(selected.source.outputURL == package.outputURL)
        #expect(selected.source.moduleName == package.moduleName)
    }

    @Test(arguments: [false, true])
    func staticProductInLinkFileList(runnable: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("OwnApp.o\nFixturePackage.o\n".utf8).write(to: root.appendingPathComponent("Host.LinkFileList"))
        let source = root.appendingPathComponent("PackageView.swift")
        let product = root.appendingPathComponent("FixturePackage.o")
        let hosts = ["Unrelated", "Linked"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["clang", "-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path,
                    name == "Linked" ? "-Xarch_arm64" : "-Xarch_x86_64", "-Wl,-filelist,Host.LinkFileList"],
                linkerWorkingDirectory: root.path, objects: [(root.appendingPathComponent("OwnApp.o"), [])],
                debugDylibEnabled: true, isRunnable: runnable && name == "Linked")
        }
        let package = NativePreviewBuild.Target(moduleName: "FixturePackage", buildableName: "FixturePackage.o",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", product.path],
            linkerWorkingDirectory: nil, objects: [(root.appendingPathComponent("PackageContent.o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        let selected = try NativePreviewStaging.selectTarget(hosts + [package], source: source, platform: .iOS)
        #expect(selected.host.outputURL == hosts[1].outputURL)
        #expect(selected.source.outputURL == package.outputURL)
        #expect(selected.source.moduleName == package.moduleName)

        var other = hosts[0]
        let list = root.appendingPathComponent("Removed.LinkFileList")
        let record = root.appendingPathComponent("Other.dat")
        other.linkCommandLine += ["-filelist", list.path, "-Xlinker", "-dependency_info", "-Xlinker", record.path]
        if !runnable { try Data("\0ld\0\u{10}Other.o\0".utf8).write(to: record) }
        let snippet = try NativePreviewStaging.selectTarget([other, hosts[1], package], source: source, platform: .iOS, forSnippet: true)
        #expect(snippet.host.outputURL == hosts[1].outputURL)
        if !runnable {
            try FileManager.default.removeItem(at: record)
            let manifest = root.appendingPathComponent("manifest.json")
            try JSONSerialization.data(withJSONObject: ["commands": [
                "Write": ["tool": "auxiliary-file", "outputs": [list.path]],
                "Ld": ["tool": "shell", "inputs": [list.path, root.appendingPathComponent("Other.o").path],
                       "outputs": [try #require(other.outputURL).path], "deps": [record.path]]
            ]]).write(to: manifest)
            other.buildManifest = manifest
            let recovered = try NativePreviewStaging.selectTarget([other, hosts[1], package], source: source, platform: .iOS, forSnippet: true)
            #expect(recovered.host.outputURL == hosts[1].outputURL)
            let missingList = #expect(throws: NativePipelineRequired.self) { try other.linkedInputs() }
            #expect(missingList?.reason?.contains(list.lastPathComponent) == true)
            other.linkCommandLine.append(product.path)
            let ambiguous = #expect(throws: NativePipelineRequired.self) {
                try NativePreviewStaging.selectTarget([other, hosts[1], package], source: source, platform: .iOS, forSnippet: true)
            }
            #expect(ambiguous?.reason?.contains(source.lastPathComponent) == true)
        }
    }

    @Test func aSuffixedArchiveCanProvideTheSelectedSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("libCore_debug.a")
        try Data().write(to: archive)
        try "@Included.cfg\n-Wl,-map,<CFGDIR>/Symbols/Original.map"
            .write(to: root.appendingPathComponent("Link.cfg"), atomically: true, encoding: .utf8)
        try "# Link the debug archive\n-Wl,-image_suffix,_debug\n$-Wl,-force_load,<CFGDIR>/libCore.a"
            .write(to: root.appendingPathComponent("Included.cfg"), atomically: true, encoding: .utf8)
        let target = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["clang", "--config=./Link.cfg",
                "-Wa,-defsym,VALUE=42",
                "-Xclang", "-fverify-debuginfo-preserve", "-Xclang", "-fverify-debuginfo-preserve-export=Verify.json",
                "-Xclang", "-split-dwarf-output", "-Xclang", "Original.dwo"],
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: true)
        #expect(try target.linksProduct(at: archive))
        let staged = try NativePreviewStaging.stagedLinkCommand(target, arguments: target.linkedInputs().driverArguments,
            output: root.appendingPathComponent("Staged"), directory: root) { $0 == archive.path ? "Replacement.a" : $0 }
        #expect(!staged.contains("Original.dwo"))
        #expect(!staged.contains { $0.contains("Verify.json") })
        #expect(!staged.contains { $0.contains("Link.cfg") || $0.contains("Symbols/Original.map") })
        #expect(staged.contains(root.appendingPathComponent("Original.map").path))
        #expect(staged.contains("-Wa,-defsym,VALUE=42"))
        #expect(try target.linkedInputs(in: staged).files.map(\.lastPathComponent) == ["Replacement.a"])
        try Data().write(to: root.appendingPathComponent("libCore_debug.dylib"))
        var library = target
        library.linkCommandLine = ["libtool", "-static", "-L", root.path, "-lCore_debug", "-o", "libMerged.a"]
        #expect(try library.linkedInputs().files == [archive])

        let framework = root.appendingPathComponent("system/Core.framework")
        let version = framework.appendingPathComponent("Versions/Current")
        try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true)
        let debug = version.appendingPathComponent("Core_debug")
        try Data().write(to: debug)
        let fallback = framework.appendingPathComponent("Core")
        try Data().write(to: fallback)
        library.linkCommandLine = ["clang", "-framework", "Core,_debug", "-Fsystem"]
        #expect(try library.linkedInputs().files == [fallback])
        library.linkCommandLine.append("-Wl,-search_in_sparse_frameworks")
        #expect(try library.linksProduct(at: debug))
        library.linkCommandLine = ["clang", "-Fsystem", "-Wl,-search_in_sparse_frameworks,-image_suffix,_debug", "-framework", "Core"]
        #expect(try library.linkedInputs().files == [fallback])
        try FileManager.default.removeItem(at: fallback)
        #expect(try library.linksProduct(at: debug))
    }

    @Test func forcedArchiveInputsFollowDarwinClangLinkOrder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let list = directory.appendingPathComponent("Objects.list")
        try Data("Registration.o\n".utf8).write(to: list)
        let target = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.o", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["clang", "-F", "Driver", "-Wl,-F,Forwarded", "-Xarch_arm64", "-map", "Main.o",
                "-iframeworkwithsysroot", "SDKFrameworks",
                "-Xlinker", "-force_load", "-Xlinker", "Forwarded.a",
                "-Wl,-L,Last", "-L", "First", "-Xarch_arm64", "-Wl,-L,Scoped",
                "-Wl,-platform_version,macos,15.4,27.3,-headerpad,0x2000,-compatibility_version,1.0,-current_version,1.1",
                "-Wl,-allowable_client,Client,-umbrella,Parent,-sub_umbrella,Child,-sub_library,libPart,-client_name,App",
                "-Wl,-duplicate_symbols,warning,-arch_variant_lto_cache_mismatch,suppress,-read_only_relocs,error",
                "-Wl,-poison_symbol,_unused,-multiply_defined,warning",
                "-Xarch_arm64", "Omitted.o", "-Xarch_arm64", "-Wl,-force_load,Scoped.a", "-force_load", "Direct.a",
                "-Wl,-filelist", "-u_register", "-u", "_second", "-Xlinker", list.path, "-Fsystem", "-o", "Host.o"],
            linkerWorkingDirectory: "/build", objects: [], debugDylibEnabled: false, isRunnable: false,
            inheritedLibraryPaths: ["Env", "Other"])
        let paths = try target.compilerSearchPaths(in: [
            "-Xcc", "-Xarch_x86_64", "-F", "Driver", "-Xcc", "-FIntel",
            "-Xfrontend", "-F", "-working-directory", "/work", "-Xfrontend", "/Vendor",
            "-Xcc", "-Xarch_arm64", "-Xcc", "-LDevice",
            "-Xfrontend", "-Xcc", "-Xfrontend", "-Xarch_x86_64",
            "-Xfrontend", "-Xcc", "-Xfrontend", "-LIntel",
            "-Xcc", "-Xarch_host", "-Xcc", "-iframeworkSystem",
            "-Lrelative", "-Xclang-linker", "-working-directory", "-Xclang-linker", "/other",
            "-Xlinker", "-L/Link", "-Xlinker", "-F/Link", "-Xclang-linker", "-L/Clang",
            "-Xclang-linker", "-F", "-Xclang-linker", "/Clang",
            "-Xclang-linker", "-Xlinker", "-Xclang-linker", "-F/Nested",
        ], relativeTo: directory)
        #expect(paths.filter { $0.argument == "-L" }.map(\.url.path)
            == ["/other/relative", "/work/relative", "/work/Device", "/Clang", "/Link"])
        #expect(paths.filter { $0.argument != "-L" }.map(\.url.path)
            == ["/Link", "/Nested", "/work/Driver", "/Vendor", "/work/System", "/Clang"])
        let outer = directory.appendingPathComponent("Outer.rsp")
        let nested = directory.appendingPathComponent("Inner File.rsp")
        try Data("@'Inner File.rsp'".utf8).write(to: outer)
        try Data("-LVendor".utf8).write(to: nested)
        var files: Set<URL> = []
        let forwarded = try target.compilerSearchPaths(in: [
            "-Xclang-linker", "-Xarch_x86_64", "-Xclang-linker", "-Wl,@Missing.rsp",
            "-Xclang-linker", "-Wl,-rpath,@loader_path/Frameworks,@Outer.rsp",
            "-Xclang-linker", "-working-directory", "-Xclang-linker", directory.path,
        ], relativeTo: directory.deletingLastPathComponent()) { file, exists in
            #expect(exists)
            files.insert(file)
        }
        #expect(files == [outer, nested])
        #expect(forwarded.map(\.url.path) == [directory.appendingPathComponent("Vendor").path])
        let inputs = try target.linkedInputs()
        #expect(inputs.files.map(\.lastPathComponent) == ["Direct.a", "Scoped.a", "Main.o", "Forwarded.a", "Registration.o"])
        #expect(inputs.searchPaths.map(\.url.lastPathComponent) == ["First", "Scoped", "Env", "Other", "Forwarded", "Last", "Driver", "system"])
        let output = directory.appendingPathComponent("Staged.o")
        var staged = target
        staged.linkCommandLine = try NativePreviewStaging.stagedLinkCommand(target, arguments: inputs.driverArguments,
            output: output, directory: directory) { $0 }
        #expect(staged.outputURL == output)
        #expect(try staged.linkedInputs().files == inputs.files)
        let missing = #expect(throws: NativePipelineRequired.self) {
            try target.linkedInputs(in: target.linkCommandLine + ["-Wl,@Removed.rsp"])
        }
        #expect(missing?.reason?.contains("Removed.rsp") == true)
    }

    @Test func clangOnlyTranslatesStandardLibraryRequestsInTheDriver() throws {
        let target = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: ["clang", "Main.o", "-lstdc++", "-Wl,-lstdc++"],
            linkerWorkingDirectory: "/build", objects: [], debugDylibEnabled: false, isRunnable: true)
        func libraries(_ flags: [String]) throws -> [String] {
            try target.linkedInputs(in: target.linkCommandLine + flags).items.compactMap {
                guard case .library(let library) = $0 else { return nil }
                return library.name
            }
        }
        #expect(try libraries([]) == ["c++", "stdc++"])
        #expect(try libraries(["-nostdlib++"]) == ["stdc++", "stdc++"])
        #expect(try libraries(["-stdlib=libstdc++"]) == ["stdc++", "stdc++"])
        #expect(try libraries(["-Wl,-possible-lswiftCore,-possible_framework,AppKit"]) == ["c++", "stdc++", "swiftCore", "AppKit"])
        #expect(try libraries(["-Wl,-lazy-lSupport,-lazy_framework,Marker,-lazy_library,Plugin.dylib"]) == ["c++", "stdc++", "Support", "Marker"])
    }

    @Test func clangCanLinkTheObjectiveCRuntimeThroughARC() throws {
        let target = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: ["clang", "Main.o"],
            linkerWorkingDirectory: "/build", objects: [], debugDylibEnabled: false, isRunnable: true)
        func linksRuntime(_ flags: [String]) throws -> Bool {
            try target.linkedInputs(in: target.linkCommandLine + flags).linksObjectiveCRuntime
        }
        #expect(try linksRuntime(["-fno-objc-arc", "-fobjc-arc"]))
        #expect(try !linksRuntime(["-fobjc-arc", "-fno-objc-arc"]))
        #expect(try linksRuntime(["-fobjc-link-runtime", "-fno-objc-arc"]))
        #expect(try !linksRuntime(["-fobjc-arc", "-nodefaultlibs"]))
        let direct = try target.linkedInputs(in: target.linkCommandLine + ["-ObjC++"])
        #expect(direct.arguments.map(\.value).contains("-ObjC"))
        let forwarded = try target.linkedInputs(in: target.linkCommandLine + ["-Wl,-ObjC++"])
        #expect(!forwarded.arguments.map(\.value).contains("-ObjC"))
    }

    @Test(arguments: ["/usr/bin/false", "/usr/bin/true"])
    func unavailableSwiftLinkOptionsRequireTheNativePipeline(helper: String) async throws {
        let installation = try await previewInstallation()
        await #expect(throws: NativePipelineRequired.self) {
            _ = try await SwiftLinkOptions.load(using: URL(filePath: helper), installation: installation)
        }
    }

    @Test func swiftForwardsDirectLinkerInputsBeforeClangArguments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let clang = root.appendingPathComponent("Link Inputs")
        try FileManager.default.createDirectory(at: clang, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("Tail.o\n".utf8).write(to: clang.appendingPathComponent("Tail.LinkFileList"))
        var host = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["swiftc", "-target", NativePreviewPlatform.macOS.triple, "-module-name", "Host", "Sample.a", "Main.o",
                "-Xlinker", "-x", "-Xlinker", "-map", "-Xlinker", "/build/Host.map",
                "-Fsystem", "SDK", "-Xclang-linker", "-working-directory", "-Xclang-linker", "Link Inputs",
                "-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl,-force_load",
                "-Xclang-linker", "Source.a", "-Xclang-linker", "-Xlinker",
                "-Xcc", "-DFIXTURE", "-Xclang-linker", "Nested.a", "-Xlinker", "Direct.a", "-Xlinker", "-force_load", "-o", "Host",
                "-Xclang-linker", "-Fsystem",
                "--", "-Fsystem", "-D", "DEBUG", "-Xlinker", "-filelist", "-Xlinker", "Tail.LinkFileList"],
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: true)
        try await host.resolveLinkCommand(swiftOptions: { try await SwiftLinkOptions.read(from: previewInstallation()) }) { nil }
        let inputs = try host.linkedInputs()
        #expect(inputs.files.map(\.lastPathComponent) == ["Sample.a", "Main.o", "Tail.o", "Direct.a", "Source.a", "Nested.a"])
        #expect(inputs.files.allSatisfy { $0.deletingLastPathComponent().path == clang.path })
        let command = try NativePreviewStaging.stagedLinkCommand(host, arguments: inputs.driverArguments,
            output: root.appendingPathComponent("Staged"), directory: root) { $0 == "Source.a" ? nil : $0 }
        let staged = try host.linkedInputs(in: command)
        #expect(staged.files.map(\.lastPathComponent) == ["Sample.a", "Main.o", "Tail.o", "Direct.a", "Nested.a"])
        #expect(staged.searchPaths.map(\.url.lastPathComponent) == ["system", "SDK", "system"])
        #expect(command.contains(root.appendingPathComponent("Host.map").path))
        #expect(!command.contains("-force_load"))
    }

    private func linkProcess(installation: NativeXcodeInstallation, artifacts: URL) -> NativePreviewProcess {
        // /usr/bin/swift can add LIBRARY_PATH. Clang inserts it between
        // -Xarch linker flags and their positional operands in these fixtures.
        var environment = ProcessInfo.processInfo.environment
        environment["LIBRARY_PATH"] = nil
        return NativePreviewProcess(installation: installation, artifacts: artifacts, baseEnvironment: environment)
    }

    @Test(arguments: ["-filelist", "-map", "-Xlinker", "-Wl", "-Xarch"])
    func swiftLinkPreservesPositionalInputsAndDriverOptions(option: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let stage = root.appendingPathComponent("Stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let source = root.appendingPathComponent("Main.c")
        let main = root.appendingPathComponent("Main.o")
        let libraryDirectory = option == "-Xlinker" ? root.appendingPathComponent("Override") : root
        let library = libraryDirectory.appendingPathComponent(option == "-Wl" ? "libocation_debug.dylib" : "libocation.dylib")
        if option == "-Xlinker" {
            let shadowed = root.appendingPathComponent("libocation.dylib")
            try await compilePreviewLibrary(at: shadowed, value: 13, platform: .macOS, installName: shadowed.path)
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", shadowed.path])
        }
        try await compilePreviewLibrary(at: library, value: 42, platform: .macOS, installName: library.path)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", library.path])
        try Data(#"int puts(const char *); int preview_fixture_value(void); int main(void) { puts("linked"); return preview_fixture_value() != 42; }"#.utf8)
            .write(to: source)
        let optimizations = option == "-Xlinker" ? ["-flto"] : option == "-Wl" ? ["-flto=thin"] : []
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang"] + optimizations + ["-c", source.path, "-o", main.path])
        let list = option != "-map"
        let operand = root.appendingPathComponent(list ? "Host's List.LinkFileList" : "Host \\ original.map")
        let original = Data((list ? main.path + "\n" : "existing map").utf8)
        try original.write(to: operand)
        let inputs = list ? ["-library-level", "api", "-language-mode", "6"]
            : ["-I", root.path, operand.path, "-Xlinker", main.path]
        let runtime = list ? ["-no-link-objc-runtime", "-link-objc-runtime"] : ["-link-objc-runtime", "-no-link-objc-runtime"]
        let product = root.appendingPathComponent("Host")
        try original.write(to: product)
        let report = root.appendingPathComponent("Host.opt.yaml")
        let cache = root.appendingPathComponent("Build Cache", isDirectory: true)
        var commandLine = ["swiftc", "-sdk", sdk, "-target", NativePreviewPlatform.macOS.triple] + runtime + inputs
        commandLine += ["-L", root.path, "-location", "-o", product.path]
        switch option {
        case "-Xlinker":
            try original.write(to: report)
            commandLine += ["-Xlinker", "-mllvm", "-Xlinker", "-lto-pass-remarks-output",
                            "-Xclang-linker", "-Wl,-mllvm," + report.path]
            commandLine += ["--", "-L" + libraryDirectory.path, "-Xlinker", "-filelist", "-Xlinker", operand.path]
        case "-Wl":
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
            commandLine += ["-Xclang-linker", "-Wl,-cache_path_lto," + cache.path + ",-prune_interval_lto,0,-prune_after_lto,3600,-max_relative_cache_size_lto,25"]
            commandLine += ["-driver-filelist-threshold", "1", "--", "-Wl,-image_suffix,_debug,-filelist," + operand.path]
        case "-Xarch":
            commandLine += ["--", "-Xarch_arm64", "-Wl,-filelist," + operand.path]
        default:
            commandLine += ["-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl," + option]
            if list { commandLine += ["--", operand.path] }
        }
        var host = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: commandLine,
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: true)
        let installation = try await previewInstallation()
        let process = linkProcess(installation: installation, artifacts: root)
        try await host.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
        let linked = try host.linkedInputs()
        #expect(linked.files == (list ? [main, library] : [library, main]))
        #expect(linked.linksObjectiveCRuntime == list)
        let output = stage.appendingPathComponent("Host")
        let command = try NativePreviewStaging.stagedLinkCommand(host, arguments: linked.driverArguments,
            output: output, directory: stage, linkerArguments: ["-why_load"]) { $0 }
        let plan = try await process.xcrun(["--sdk", "macosx", command[0], "-driver-print-jobs"] + command.dropFirst())
        #expect(plan.contains("-fobjc-link-runtime") == list)
        #expect(plan.contains("-Xlinker -why_load"))
        _ = try await process.xcrun(["--sdk", "macosx"] + command)
        if option == "-Xlinker" { #expect(try Data(contentsOf: report) == original) }
        if option == "-Wl" { #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).isEmpty) }
        #expect(try Data(contentsOf: product) == original)
        #expect(try await previewBinaryOutput(output.path, []) == "linked\n")
        #expect(try Data(contentsOf: operand) == original)
    }

    @Test(arguments: ["archive", "autolink", "forwarded", "object", "filelist", "working", "joined", "scoped", "tilde", "stdin",
                      "ordered", "orderedLinker", "orderedClang", "orderedScoped", "scopedForceLoad", "scopedList", "orderedForceLoad", "module"])
    func swiftPreviewHostReplacesItsStaticInputs(kind: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Staged/Preview.app")
        let products = app.appendingPathComponent("Contents/Frameworks")
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = try await previewInstallation()
        let process = NativePreviewProcess(installation: installation, artifacts: root)
        let compiler = try await process.xcrun(["--find", "swiftc"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let sdk = try await process.xcrun(["--sdk", "macosx", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let code = root.appendingPathComponent("Source.c")
        let object = switch kind {
        case "working", "joined": root.appendingPathComponent("Input/-Xarch_arm64.o")
        case "tilde": root.appendingPathComponent("~/Input/~/Source.o")
        default: root.appendingPathComponent("Source.o")
        }
        try FileManager.default.createDirectory(at: object.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archive = root.appendingPathComponent("libSource.a")
        try Data("int preview_value(void) { return 42; }".utf8).write(to: code)
        let compile = ["clang", "-c", code.path, "-o", object.path]
        _ = try await process.xcrun(["--sdk", "macosx"] + compile)
        let archiveCommand = ["libtool", "-static", object.path, "-o", archive.path]
        let input = ["archive", "autolink", "forwarded"].contains(kind) ? archive : object
        if input == archive { _ = try await process.xcrun(archiveCommand) }
        var sourceCommand = input == archive ? archiveCommand : compile
        let inputs: [String]
        let module = root.appendingPathComponent("Original.swiftmodule")
        let scanDiagnostics = root.appendingPathComponent("Scan.dia")
        switch kind {
        case "autolink":
            let client = root.appendingPathComponent("Client.o")
            _ = try await process.xcrun(["--sdk", "macosx", "clang", "-Xclang", "--linker-option=-lSource",
                "-c", "-x", "c", "/dev/null", "-o", client.path])
            inputs = [client.path, "-L", root.path, "-Xlinker", "-all_load",
                "-Xlinker", "-dependency_info", "-Xlinker", root.appendingPathComponent("Host.dat").path]
        case "module":
            let extra = root.appendingPathComponent("Linked.swift")
            try "public func linked() -> Int { 13 }".write(to: extra, atomically: true, encoding: .utf8)
            try Data("original".utf8).write(to: module)
            try Data("scan".utf8).write(to: scanDiagnostics)
            inputs = ["-parse-as-library", "-emit-module-path", module.path, "-ir-output-dir", root.path, "-sil-output-dir", root.path,
                      "-explicit-module-build", "-dependency-scan-serialize-diagnostics-path", scanDiagnostics.path, extra.path, input.path]
        case "forwarded": inputs = ["--", "-Wl,-force_load," + input.path]
        case "working": inputs = ["-working-directory", object.deletingLastPathComponent().path, "--", object.lastPathComponent]
        case "joined": inputs = ["-working-directory=Input", "-F", "Frameworks", "-FJoined", "--", object.lastPathComponent]
        case "tilde": inputs = ["-working-directory", "~/Input", "--", "~/Source.o"]
        case "stdin": inputs = ["-working-directory", root.path, "--", "-", object.path]
        case "ordered", "orderedLinker", "orderedClang", "orderedScoped":
            let main = root.appendingPathComponent("Main.o")
            let other = root.appendingPathComponent("Other.o")
            _ = try await process.xcrun(["--sdk", "macosx", "clang", "-c", "-x", "c", "/dev/null", "-o", main.path])
            try FileManager.default.copyItem(at: main, to: other)
            inputs = switch kind {
            case "orderedLinker": ["-Xlinker", object.path, "-Xlinker", other.path, "--", main.path]
            case "orderedClang": [main.path, "-Xclang-linker", "-Wl," + object.path + "," + other.path]
            case "orderedScoped": [main.path, "-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl," + object.path + "," + other.path]
            default: ["-Xlinker", other.path, "--", main.path, object.path]
            }
        case "scoped", "scopedForceLoad", "scopedList", "orderedForceLoad":
            let extra = root.appendingPathComponent("Extra.o")
            let combined = root.appendingPathComponent("Combined.o")
            _ = try await process.xcrun(["--sdk", "macosx", "clang", "-c", "-x", "c", "/dev/null", "-o", extra.path])
            sourceCommand = ["clang", "-r", "-nostdlib", extra.path, object.path, "-o", combined.path]
            _ = try await process.xcrun(["--sdk", "macosx"] + sourceCommand)
            let scoped = ["-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl," + extra.path]
            if kind == "orderedForceLoad" {
                let other = root.appendingPathComponent("Other.o")
                let main = root.appendingPathComponent("Main.o")
                try FileManager.default.copyItem(at: extra, to: other)
                try FileManager.default.copyItem(at: extra, to: main)
                inputs = ["-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl," + other.path + "," + extra.path,
                          "--", "-force_load", object.path, main.path]
            } else if kind == "scopedList" {
                let list = root.appendingPathComponent("Host.LinkFileList")
                try Data((extra.path + "\n").utf8).write(to: list)
                inputs = ["-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl,-filelist," + list.path, object.path]
            } else if kind == "scopedForceLoad" {
                inputs = scoped + ["--", "-Wl,-force_load," + object.path]
            } else {
                inputs = scoped + [object.path]
            }
        case "filelist":
            let list = root.appendingPathComponent("Host.LinkFileList")
            try Data((object.path + "\n").utf8).write(to: list)
            inputs = ["-driver-filelist-threshold", "1", "--", "-Wl,-filelist," + list.path]
        default: inputs = ["-working-directory", root.path, input.path]
        }
        let source = NativePreviewBuild.Target(moduleName: "Source", buildableName: input.lastPathComponent, sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: sourceCommand, linkerWorkingDirectory: root.path,
            objects: [(object, [code])], debugDylibEnabled: false, isRunnable: false)
        var host = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: [compiler, "-sdk", sdk, "-emit-library", "-o",
                              kind == "joined" ? "Host.dylib" : root.appendingPathComponent("Host.dylib").path] + inputs,
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: true, isRunnable: true)
        if kind == "autolink" { _ = try await process.run(compiler, Array(host.linkCommandLine.dropFirst())) }
        try await host.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
        #expect(try host.linksProduct(at: input))
        if kind == "joined" {
            #expect(host.outputURL == root.appendingPathComponent("Input/Host.dylib"))
            let paths = try host.linkedInputs().searchPaths
            #expect(paths.map(\.url.path) == ["Frameworks", "Joined"].map { root.appendingPathComponent("Input/" + $0).path })
        }
        let linked = try await NativePreviewStaging.linkStaticProduct(source, host: host, in: app, products: products, platform: .macOS,
            process: process)
        if kind == "module" {
            #expect(try Data(contentsOf: module) == Data("original".utf8))
            #expect(try Data(contentsOf: scanDiagnostics) == Data("scan".utf8))
            for name in ["Linked.ll", "Linked.sil"] {
                #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
            }
            let symbols = try await process.xcrun(["nm", "-gUj", linked.url.path])
            let names = try await process.xcrun(["swift-demangle"] + symbols.split(separator: "\n").map(String.init))
            #expect(names.contains("Host.linked()"))
        }
        if kind == "orderedForceLoad" {
            #expect(linked.linkInputs.map(\.lastPathComponent) == ["Combined.o", "Other.o", "Main.o"])
        } else if kind == "orderedScoped" {
            #expect(linked.linkInputs.map(\.lastPathComponent) == ["Source.o", "Other.o", "Main.o"])
        } else if kind.hasPrefix("ordered") {
            #expect(linked.linkInputs.map(\.lastPathComponent) == ["Main.o", "Source.o", "Other.o"])
        }
        let symbols = try await process.xcrun(["nm", "-gUj", linked.url.path])
        #expect(symbols.contains("_preview_value"))
    }

    @Test(arguments: [false, true])
    func stagedAppCleanupPreservesArtifacts(fails: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = root.appendingPathComponent("preview.png")
        let log = root.appendingPathComponent("process.log")
        try Data("snapshot".utf8).write(to: snapshot)
        try Data("diagnostic".utf8).write(to: log)
        var stagedApp: URL?
        do {
            let value = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
                let app = directory.appendingPathComponent("PreviewAgent.app")
                stagedApp = app
                try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
                try Data("application".utf8).write(to: app.appendingPathComponent("Executable"))
                let products = app.deletingLastPathComponent().appendingPathComponent("Products/Debug")
                try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
                try Data("source image".utf8).write(to: products.appendingPathComponent("Source.dylib"))
                if fails { throw NativePipelineRequired() }
                return "rendered"
            }
            #expect(!fails)
            #expect(value == "rendered")
        } catch {
            #expect(fails)
            #expect(error is NativePipelineRequired)
        }
        let app = try #require(stagedApp)
        #expect(!FileManager.default.fileExists(atPath: app.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: snapshot) == Data("snapshot".utf8))
        #expect(try Data(contentsOf: log) == Data("diagnostic".utf8))
    }

    @Test(arguments: [NativePreviewPlatform.iOS, .macOS], [false, true])
    func frameworkUsesAnEmbeddedAppOrItsOwnProduct(platform: NativePreviewPlatform, embedded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FrameworkView.swift")
        let binary = root.appendingPathComponent("FixtureKit.framework/FixtureKit")
        try await compilePreviewLibrary(at: binary, platform: platform)
        let framework = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: platform.rawValue, sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", binary.path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        var targets = [framework]
        if embedded {
            let app = root.appendingPathComponent("Host.app")
            let copy = platform.frameworksDirectory(in: app).appendingPathComponent("FixtureKit.framework/FixtureKit")
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: binary, to: copy)
            targets.append(NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.app", sdkRoot: platform.rawValue,
                sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", platform.executableDirectory(in: app).appendingPathComponent("Host.debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: true))
        }
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: platform)
        #expect(selected.source.moduleName == "FixtureKit")
        #expect(selected.host.moduleName == (embedded ? "Host" : "FixtureKit"))
    }

    @Test func linkedDynamicFrameworkWithoutEmbeddingUsesItsOwnProduct() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FrameworkView.swift")
        let binary = root.appendingPathComponent("FixtureKit.framework/FixtureKit")
        try await compilePreviewLibrary(at: binary, platform: .macOS)
        let framework = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", binary.path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        let appImage = root.appendingPathComponent("Host.app/Contents/MacOS/Host.debug.dylib")
        let app = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.app", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: [binary.path, "-o", appImage.path],
            linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: true)
        let selected = try NativePreviewStaging.selectTarget([framework, app], source: source, platform: .macOS)
        #expect(selected.source.moduleName == "FixtureKit")
        #expect(selected.host.moduleName == "FixtureKit")
    }

    @Test(arguments: [false, true])
    func staticFrameworkUsesItsOwnProductOrItsLinkedApp(forceLoad: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FrameworkPreview.swift")
        let coreSource = root.appendingPathComponent("FrameworkCore.swift")
        let binary = root.appendingPathComponent("FixtureKit.framework/FixtureKit")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        let object = root.appendingPathComponent("FrameworkPreview.o")
        let core = root.appendingPathComponent("FrameworkCore.o")
        let previewCode = root.appendingPathComponent("FrameworkPreviewValue.c")
        let previewObject = root.appendingPathComponent("FrameworkPreviewValue.o")
        let packageCode = root.appendingPathComponent("Package.c")
        let packageObject = root.appendingPathComponent("Package.o")
        let mergedCode = root.appendingPathComponent("Merged.c")
        let mergedObject = root.appendingPathComponent("Merged.o")
        let mergedArchive = root.appendingPathComponent("Merged.a")
        let support = root.appendingPathComponent("Vendor/libSupport.dylib")
        let supportCode = root.appendingPathComponent("Support.c")
        try FileManager.default.createDirectory(at: support.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("int support_value(void) { return 10; }".utf8).write(to: supportCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-dynamiclib", supportCode.path,
            "-Wl,-install_name,@rpath/libSupport.dylib", "-o", support.path])
        try Data("int package_value(void) { return 8; }".utf8).write(to: packageCode)
        try Data("int merged_value(void) { return 4; }".utf8).write(to: mergedCode)
        for (code, output) in [(packageCode, packageObject), (mergedCode, mergedObject)] {
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", code.path, "-o", output.path])
        }
        try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", mergedObject.path, "-o", mergedArchive.path])
        try Data("""
        extern int support_value(void), package_value(void), merged_value(void);
        extern const char *zlibVersion(void);
        int static_preview_value(void) { return support_value() + package_value() + merged_value() + (zlibVersion() != 0 ? 0 : 1); }
        """.utf8).write(to: previewCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-flto", "-c", previewCode.path, "-o", previewObject.path])
        try Data("""
        import Foundation
        @objc(HostedStaticResourceToken) public final class HostedStaticResourceToken: NSObject {}
        @_cdecl("static_core_value") public func coreValue() -> Int32 { 7 }
        """.utf8).write(to: coreSource)
        try Data("""
        import SwiftUI
        #Preview { Text("Unreferenced preview member") }
        """.utf8).write(to: source)
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let compileCommand = ["swiftc", "-parse-as-library", "-c", "-module-name", "FixtureKit", "-target",
            NativePreviewPlatform.macOS.triple, "-Fsystem", URL(filePath: sdk).appendingPathComponent("System/Library/Frameworks").path,
            source.path, "-o", object.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + compileCommand)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "swiftc", "-parse-as-library", "-c",
            "-module-name", "FixtureKit", "-target", NativePreviewPlatform.macOS.triple, coreSource.path, "-o", core.path])
        let marker = root.appendingPathComponent("Marker.framework/Marker")
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", packageObject.path, "-o", marker.path])
        let archiveCommand = ["libtool", "-static", core.path, object.path, previewObject.path, mergedArchive.path,
            "-ref-framework", "Marker", "-ref-lz", "-o", binary.path]
        try await previewBinaryOutput("/usr/bin/xcrun", archiveCommand)
        let target = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: archiveCommand,
            linkerWorkingDirectory: nil, objects: [(core, [coreSource]), (object, [source]), (previewObject, [previewCode])],
            debugDylibEnabled: false,
            isRunnable: false, compilerCommand: .init(arguments: compileCommand, workingDirectory: root))
        let standalone = try NativePreviewStaging.selectTarget([target], source: source, platform: .macOS)
        #expect(standalone.host.moduleName == "FixtureKit")
        let appURL = root.appendingPathComponent("Host.app")
        let appImage = appURL.appendingPathComponent("Contents/MacOS/Host.debug.dylib")
        let resources = appURL.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: appImage.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.StaticHost",
            "CFBundleExecutable": "Host", "CFBundleName": "Host", "CFBundlePackageType": "APPL"], format: .binary, options: 0)
            .write(to: appURL.appendingPathComponent("Contents/Info.plist"))
        try Data("host resource".utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        let appCode = root.appendingPathComponent("Host.m")
        let appObject = root.appendingPathComponent("Host.o")
        let autolink = forceLoad ? #"__asm__(".linker_option \"-framework\", \"FixtureKit\"");"# : ""
        try Data("""
        #import <Foundation/Foundation.h>
        \(autolink)
        extern int static_core_value(void), support_value(void), package_value(void), merged_value(void);
        int app_host_value(void) { return static_core_value() + support_value() + package_value(); }
        int main(void) { return 99; }
        """.utf8).write(to: appCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", appCode.path, "-o", appObject.path])
        let categoryCode = root.appendingPathComponent("Category.m")
        let categoryObject = root.appendingPathComponent("Category.o")
        let categoryArchive = root.appendingPathComponent("Category.a")
        try Data("""
        #import <Foundation/Foundation.h>
        @interface NSObject (PreviewCategory)
        -(int)previewCategoryValue;
        @end
        @implementation NSObject (PreviewCategory)
        -(int)previewCategoryValue { return 12; }
        @end
        """.utf8).write(to: categoryCode)
        let runtimeCode = root.appendingPathComponent("RuntimeOnly.m")
        let runtimeObject = root.appendingPathComponent("RuntimeOnly.o")
        let runtimeArchive = root.appendingPathComponent("libRuntimeOnly.a")
        try Data("""
        #import <Foundation/Foundation.h>
        @interface PreviewRuntimeOnly : NSObject
        -(int)runtimeValue;
        @end
        @implementation PreviewRuntimeOnly
        -(int)runtimeValue { return 13; }
        @end
        """.utf8).write(to: runtimeCode)
        for (code, output, archive) in [(categoryCode, categoryObject, categoryArchive), (runtimeCode, runtimeObject, runtimeArchive)] {
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", code.path, "-o", output.path])
            try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", output.path, "-o", archive.path])
        }
        let fileList = root.appendingPathComponent("Host.LinkFileList")
        let listedObjects = [appObject.lastPathComponent, packageObject.lastPathComponent] + (forceLoad ? [] : [core.lastPathComponent])
        try Data((listedObjects.joined(separator: "\n") + "\n").utf8).write(to: fileList)
        let compiler = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "clang"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let swiftLibraries = URL(filePath: compiler).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib/swift/macosx")
        let dependencyInfo = root.appendingPathComponent("Host_dependency_info.dat")
        let ltoOutput = root.appendingPathComponent("Host_lto.o")
        let linkMap = root.appendingPathComponent("Host.map")
        let layout = root.appendingPathComponent("Host Layout.txt")
        let graph = root.appendingPathComponent("Host.dot")
        let debugSymbols = root.appendingPathComponent("Debug Symbols")
        try FileManager.default.createDirectory(at: debugSymbols, withIntermediateDirectories: true)
        let linkSource = root.appendingPathComponent("Extra.c")
        try Data("int extra_value(void) { return 19; }".utf8).write(to: linkSource)
        try FileManager.default.copyItem(at: mergedArchive, to: root.appendingPathComponent("libSupport.a"))
        var appCommand = [compiler, "-D", "DEBUG", "-U", "RELEASE", "-Xlinker", linkMap.path,
            "-target", NativePreviewPlatform.macOS.triple, "-isysroot", sdk, "-dynamiclib", "-fobjc-link-runtime",
            "-filelist", forceLoad ? fileList.path + "," + root.path : fileList.path,
            "-F", root.path, "-L", root.path, "-L", support.deletingLastPathComponent().path, "-Xarch_arm64", "-Wl,-search_dylibs_first,-map",
            "-lSupport", "-lz", "-L" + swiftLibraries.path, "-L/usr/lib/swift", "-framework", "Foundation",
            "-Xlinker", "-load_hidden", "-Xlinker", categoryArchive.path,
            "-lRuntimeOnly", "-Wl,-force-lRuntimeOnly", "-Xlinker", "-alias", "-Xlinker", "_main",
            "-Xlinker", "___debug_main_executable_dylib_entry_point", "-install_name", "@rpath/Host.debug.dylib",
            "-Xlinker", "-dependency_info", "-Xlinker", dependencyInfo.path, "-Xlinker", "-object_path_lto", "-Xlinker", ltoOutput.path,
            "-Xlinker", "-trace_symbol_layout_file", "-Xlinker", layout.path,
            "-Xlinker", "-dot", "-Xlinker", graph.path,
            "-Xlinker", "-headerpad", "-Xlinker", "0x2000",
            "-Xlinker", "-no_adhoc_codesign", "-o", appImage.path]
        if forceLoad {
            let response = root.appendingPathComponent("Host arguments.rsp")
            let vendor = support.deletingLastPathComponent()
            let other = vendor.appendingPathComponent("FixtureKit.framework/FixtureKit")
            try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
            let code = vendor.appendingPathComponent("Other.c")
            let member = vendor.appendingPathComponent("Other.o")
            try Data("int other_value(void) { return 42; }".utf8).write(to: code)
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", code.path, "-o", member.path])
            try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", member.path, "-o", other.path])
            // The named framework and the force-loaded path refer to different archives.
            appCommand.insert(contentsOf: ["-F", vendor.path], at: 1)
            appCommand += ["-framework", "FixtureKit", "-u", "_other_value"]
            // Expanding these paths alongside the other flags exceeds Process's argument limit.
            try String(repeating: "\"-L\(root.path)\"\n", count: 4_096)
                .write(to: response, atomically: true, encoding: .utf8)
            appCommand += [mergedArchive.path, "-ObjC", "@" + response.path]
        } else { appCommand += ["-framework", "FixtureKit"] }
        appCommand += ["-Xlinker", "-force_load", "-Xlinker", forceLoad ? binary.path : mergedArchive.path, "-g", linkSource.path]
        appCommand += forceLoad ? ["-dsym-dir", debugSymbols.path] : ["-dsym-dir" + debugSymbols.path]
        let installation = try await previewInstallation()
        let process = linkProcess(installation: installation, artifacts: root)
        _ = try await process.run(compiler, Array(appCommand.dropFirst()), directory: root)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", appImage.path])
        let appSymbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", appImage.path])
        #expect(appSymbols.contains("_static_preview_value") == forceLoad)
        #expect(!NativePreviewStaging.registryNames(in: appSymbols).isEmpty == forceLoad)
        try Data(contentsOf: packageObject).write(to: ltoOutput)
        let launcher = appImage.deletingLastPathComponent().appendingPathComponent("Host")
        let preview = appImage.deletingLastPathComponent().appendingPathComponent("__preview.dylib")
        let stub = root.appendingPathComponent("Launcher.c")
        try Data("int main(void) { return 0; }".utf8).write(to: stub)
        let universal = ["--sdk", "macosx", "clang", "-arch", "arm64", "-arch", "x86_64"]
        try await previewBinaryOutput("/usr/bin/xcrun", universal + [stub.path, "-o", launcher.path])
        try await previewBinaryOutput("/usr/bin/xcrun", universal + ["-dynamiclib", supportCode.path, "-o", preview.path])
        // Cover a fully signed app and a build where only the linker signs arm64.
        if forceLoad {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", preview.path])
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", appURL.path])
        }
        let protectedFiles = [binary, support, appImage, launcher, preview, fileList, dependencyInfo, mergedArchive,
                              ltoOutput, linkMap, layout, graph, marker]
        let originals = try protectedFiles.map { try Data(contentsOf: $0) }
        let app = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.app", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: appCommand,
            linkerWorkingDirectory: root.path, objects: [(appObject, []), (packageObject, [])], debugDylibEnabled: true, isRunnable: true)
        let hosted = try NativePreviewStaging.selectTarget([target, app], source: source, platform: .macOS)
        #expect(hosted.host.moduleName == "Host")
        #expect(hosted.source.moduleName == "FixtureKit")
        // A post-build phase can remove intermediates while the archive remains usable.
        try FileManager.default.removeItem(at: previewObject)
        try FileManager.default.removeItem(at: core)
        let helper = root.appendingPathComponent("Helper")
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loader = root.appendingPathComponent("Loader.m")
        try Data("""
        #import <Foundation/Foundation.h>
        #include <dlfcn.h>
        @interface NSObject (PreviewValues)
        -(int)previewCategoryValue;
        -(int)runtimeValue;
        @end
        int main(int argc, char **argv) {
            @autoreleasepool {
                void *image = dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL);
                if (!image) { fputs(dlerror(), stderr); return 1; }
                Class token = NSClassFromString(@"HostedStaticResourceToken");
                if (!token) return 3;
                NSBundle *owner = [NSBundle bundleForClass:token];
                puts(owner.bundleIdentifier.UTF8String ?: "<missing>");
                puts([[NSString alloc] initWithContentsOfURL:[owner URLForResource:@"Marker" withExtension:@"txt"]
                    encoding:NSUTF8StringEncoding error:nil].UTF8String ?: "<missing>");
                puts(owner.bundleURL.URLByResolvingSymlinksInPath.path.UTF8String);
                if (argc > 3) return 0;
                int (*value)(void) = dlsym(image, "static_preview_value");
                int (*host)(void) = dlsym(image, "app_host_value");
                Class runtime = NSClassFromString(@"PreviewRuntimeOnly");
                BOOL category = [NSObject instancesRespondToSelector:@selector(previewCategoryValue)];
                if (!value || !host || !runtime || category != (strcmp(argv[2], "1") == 0)) return 2;
                puts(NSBundle.mainBundle.bundleIdentifier.UTF8String);
                puts([[NSString alloc] initWithContentsOfURL:[NSBundle.mainBundle URLForResource:@"Marker" withExtension:@"txt"]
                    encoding:NSUTF8StringEncoding error:nil].UTF8String);
                printf("%d %d %d %d\\n", value(), host(), category ? [NSObject.new previewCategoryValue] : 0, [[runtime new] runtimeValue]);
            }
        }
        """.utf8).write(to: loader)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-framework", "Foundation", loader.path,
            "-o", helper.appendingPathComponent("XcodeMCPPreviewRenderer").path])
        let baseline = try await process.run(helper.appendingPathComponent("XcodeMCPPreviewRenderer").path,
            [appImage.path, forceLoad ? "1" : "0", "baseline"],
            environment: ["DYLD_LIBRARY_PATH": support.deletingLastPathComponent().path])
        #expect(baseline == "dev.lynnswap.StaticHost\nhost resource\n\(appURL.resolvingSymlinksInPath().path)\n")
        let output = root.appendingPathComponent("Preview, Staging")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let staged = output.appendingPathComponent("Preview.app")
        let products = try NativePreviewStaging.prepareApp(product: appURL, helper: helper, app: staged, platform: .macOS,
            staticProduct: true)
        let linked = try await NativePreviewStaging.linkStaticProduct(hosted.source, host: hosted.host, in: staged, products: products, platform: .macOS, process: process)
        #expect(try FileManager.default.contentsOfDirectory(atPath: debugSymbols.path) == [appImage.lastPathComponent + ".dSYM"])
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: [hosted.source], targets: [target, app],
            platform: .macOS, in: products, linkedImages: [try #require(hosted.source.outputURL).resolvingSymlinksInPath(): linked])
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: products)
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies, in: products, process: process)
        let libraries = try NativePreviewStaging.registryLibraries(in: staged, previewLibraries: [linked.url])
        let paths = try NativePreviewStaging.libraryPaths(in: staged, previewLibraries: [linked.url], registryLibraries: libraries,
            sourceOutput: linked.url)
        #expect(paths == ["Contents/Frameworks/XcodeMCPPreviewSource.dylib"])
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", linked.url.path])
        #expect(!NativePreviewStaging.registryNames(in: symbols).isEmpty)
        try await NativePreviewStaging.signRenderer(in: staged, product: appURL, platform: .macOS,
            signing: ["--force", "--sign", "-"], process: process)
        _ = try await process.run("/usr/bin/codesign", ["--verify", "--strict", "--deep", staged.path])
        if forceLoad {
            #expect(try Data(contentsOf: staged.appendingPathComponent("Contents/MacOS/__preview.dylib")) == Data(contentsOf: preview))
        }
        let executable = staged.appendingPathComponent("Contents/MacOS/XcodeMCPPreviewRenderer")
        #expect(try await process.run(executable.path, [linked.url.path, forceLoad ? "1" : "0"])
            == "dev.lynnswap.StaticHost\nhost resource\n\(staged.resolvingSymlinksInPath().path)\n"
                + "dev.lynnswap.StaticHost\nhost resource\n22 25 \(forceLoad ? 12 : 0) 13\n")
        for (file, original) in zip(protectedFiles, originals) { #expect(try Data(contentsOf: file) == original, "\(file.path)") }
        #expect(!FileManager.default.fileExists(atPath: staged.appendingPathComponent("Contents/Frameworks/FixtureKit.framework").path))
    }

    @Test func staticWidgetPreviewRetainsItsNativeExtensionHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("Container.app")
        let product = parent.appendingPathComponent("Contents/PlugIns/Widget.appex")
        let image = product.appendingPathComponent("Contents/MacOS/Widget.debug.dylib")
        let executable = product.appendingPathComponent("Contents/MacOS/Widget")
        let existing = parent.appendingPathComponent("Contents/Frameworks/Existing.framework/Existing")
        let dependency = root.appendingPathComponent("Products/PreviewOnly.framework/PreviewOnly")
        let leaf = root.appendingPathComponent("Products/libPreviewLeaf.dylib")
        let archive = root.appendingPathComponent("StaticWidget.a")
        for (bundle, name, type) in [(parent, "Container", "APPL"), (product, "Widget", "XPC!")] {
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap." + name, "CFBundleExecutable": name,
                                     "CFBundleName": name, "CFBundlePackageType": type]
            if type == "XPC!" { info["NSExtension"] = ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"] }
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            try Data((name + " resource").utf8).write(to: bundle.appendingPathComponent("Contents/Resources/Marker.txt"))
        }
        for binary in [existing, dependency] {
            let resources = binary.deletingLastPathComponent().appendingPathComponent("Resources")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": "dev.lynnswap." + binary.lastPathComponent,
                        "CFBundleExecutable": binary.lastPathComponent, "CFBundlePackageType": "FMWK"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: resources.appendingPathComponent("Info.plist"))
            try Data((binary.lastPathComponent + " resource").utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        }
        let leafCode = root.appendingPathComponent("Leaf.c")
        try Data("int preview_leaf_value(void) { return 5; }".utf8).write(to: leafCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-dynamiclib", leafCode.path,
            "-install_name", "@rpath/libPreviewLeaf.dylib", "-o", leaf.path])
        for (binary, token, function, value) in [(existing, "NativeExistingToken", "existing_value", "11"),
                                                (dependency, "NativePreviewOnlyToken", "preview_dependency_value", "13 + preview_leaf_value()")] {
            let code = root.appendingPathComponent(binary.lastPathComponent + ".m")
            try Data("""
            #import <Foundation/Foundation.h>
            extern int preview_leaf_value(void);
            @interface \(token) : NSObject @end
            @implementation \(token) @end
            int \(function)(void) { return \(value); }
            """.utf8).write(to: code)
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-dynamiclib", "-framework", "Foundation", code.path,
                "-install_name", "@rpath/\(binary.lastPathComponent).framework/\(binary.lastPathComponent)",
                "-Wl,-headerpad_max_install_names", "-o", binary.path] + (binary == dependency ? [leaf.path] : []))
        }
        let coreCode = root.appendingPathComponent("Core.m")
        let coreObject = root.appendingPathComponent("Core.o")
        let previewCode = root.appendingPathComponent("PreviewValue.c")
        let previewObject = root.appendingPathComponent("PreviewValue.o")
        let source = root.appendingPathComponent("WidgetPreview.swift")
        let registryObject = root.appendingPathComponent("WidgetPreview.o")
        try Data("""
        #import <Foundation/Foundation.h>
        @interface NativeWidgetToken : NSObject @end
        @implementation NativeWidgetToken @end
        int static_core_value(void) { return 7; }
        """.utf8).write(to: coreCode)
        try Data("""
        __asm__(".linker_option \\\"-framework\\\", \\\"PreviewOnly\\\"");
        extern int preview_dependency_value(void);
        int static_preview_value(void) { return preview_dependency_value() + 3; }
        """.utf8).write(to: previewCode)
        for (code, object) in [(coreCode, coreObject), (previewCode, previewObject)] {
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", code.path, "-o", object.path])
        }
        try Data("import SwiftUI\n#Preview { Text(\"Static widget preview\") }\n".utf8).write(to: source)
        let compileCommand = ["swiftc", "-parse-as-library", "-c", "-module-name", "StaticWidget", "-target",
            NativePreviewPlatform.macOS.triple, "-F", dependency.deletingLastPathComponent().deletingLastPathComponent().path,
            "-L", leaf.deletingLastPathComponent().path, source.path, "-o", registryObject.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + compileCommand)
        let archiveCommand = ["libtool", "-static", coreObject.path, previewObject.path, registryObject.path, "-o", archive.path]
        try await previewBinaryOutput("/usr/bin/xcrun", archiveCommand)
        let sourceTarget = NativePreviewBuild.Target(moduleName: "StaticWidget", buildableName: archive.lastPathComponent,
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: archiveCommand,
            linkerWorkingDirectory: root.path, objects: [(coreObject, []), (previewObject, []), (registryObject, [source])],
            debugDylibEnabled: false, isRunnable: false, compilerCommand: .init(arguments: compileCommand, workingDirectory: root))
        let hostCode = root.appendingPathComponent("Widget.m")
        let hostObject = root.appendingPathComponent("Widget.o")
        try Data("""
        #import <Foundation/Foundation.h>
        extern int static_core_value(void), existing_value(void);
        int widget_host_value(void) { return static_core_value() + existing_value(); }
        """.utf8).write(to: hostCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", hostCode.path, "-o", hostObject.path])
        let compiler = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "clang"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let swiftLibraries = URL(filePath: compiler).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib/swift/macosx")
        let hostCommand = [compiler, "-target", NativePreviewPlatform.macOS.triple, "-isysroot", sdk, "-dynamiclib", "-fobjc-link-runtime",
            hostObject.path, archive.path, "-framework", "Foundation", "-F", existing.deletingLastPathComponent().deletingLastPathComponent().path,
            "-framework", "Existing", "-L" + swiftLibraries.path, "-L/usr/lib/swift", "-install_name", "@rpath/Widget.debug.dylib",
            "-Wl,-no_adhoc_codesign", "-o", image.path]
        let developer = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developer)), artifacts: root)
        _ = try await process.run(compiler, Array(hostCommand.dropFirst()), directory: root)
        let host = NativePreviewBuild.Target(moduleName: "Widget", buildableName: "Widget.appex", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: hostCommand, linkerWorkingDirectory: root.path,
            objects: [(hostObject, [])], debugDylibEnabled: true, isRunnable: false)
        let loader = root.appendingPathComponent("WidgetStub.m")
        try Data("""
        #import <Foundation/Foundation.h>
        #include <dlfcn.h>
        extern int widget_host_value(void);
        int main(void) {
            @autoreleasepool {
                int (*preview)(void) = dlsym(RTLD_DEFAULT, "static_preview_value");
                NSMutableDictionary *result = [@{@"hostValue": @(widget_host_value()),
                    @"previewValue": preview ? @(preview()) : NSNull.null} mutableCopy];
                for (NSString *name in @[@"main", @"NativeWidgetToken", @"NativeExistingToken", @"NativePreviewOnlyToken"]) {
                    Class token = NSClassFromString(name);
                    NSBundle *bundle = [name isEqualToString:@"main"] ? NSBundle.mainBundle : token ? [NSBundle bundleForClass:token] : nil;
                    if (!bundle) continue;
                    result[name] = @{@"identifier": bundle.bundleIdentifier ?: NSNull.null,
                        @"path": bundle.bundleURL.URLByResolvingSymlinksInPath.path,
                        @"resource": [[NSString alloc] initWithContentsOfURL:[bundle URLForResource:@"Marker" withExtension:@"txt"]
                            encoding:NSUTF8StringEncoding error:nil] ?: NSNull.null};
                }
                NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
                fwrite(data.bytes, 1, data.length, stdout);
            }
        }
        """.utf8).write(to: loader)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-framework", "Foundation", loader.path, image.path,
            "-Wl,-rpath,@executable_path", "-Wl,-rpath,@executable_path/../../../../Frameworks", "-o", executable.path])
        let parentCode = root.appendingPathComponent("Container.c")
        try Data("int main(void) { return 0; }".utf8).write(to: parentCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", parentCode.path,
            "-o", parent.appendingPathComponent("Contents/MacOS/Container").path])
        for binary in [leaf, dependency.deletingLastPathComponent(), existing.deletingLastPathComponent(), image] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", binary.path])
        }
        let entitlements = root.appendingPathComponent("Entitlements.plist")
        try PropertyListSerialization.data(fromPropertyList: ["com.apple.security.get-task-allow": true], format: .xml, options: 0)
            .write(to: entitlements)
        for bundle in [product, parent] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", "--entitlements", entitlements.path, bundle.path])
        }
        let originalSymbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", image.path])
        #expect(!originalSymbols.contains("_static_preview_value"))
        #expect(NativePreviewStaging.registryNames(in: originalSymbols).isEmpty)
        let baseline = try await process.run(executable.path, [])
        let files = try #require(FileManager.default.enumerator(at: parent, includingPropertiesForKeys: [.isRegularFileKey]))
        let protectedFiles = try files.compactMap { $0 as? URL }.filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
            + [archive, dependency, leaf]
        let originalBytes = try protectedFiles.map { try Data(contentsOf: $0) }
        let staged = try await NativePreviewStaging.prepareNativeExtension(source: sourceTarget, host: host, containingApp: parent,
            in: root.appendingPathComponent("NativePreview"), targets: [sourceTarget, host], platform: .macOS, process: process)
        let stagedProduct = staged.appendingPathComponent("Contents/PlugIns/Widget.appex")
        let stagedImage = stagedProduct.appendingPathComponent("Contents/MacOS/Widget.debug.dylib")
        let augmented = try await process.run(stagedProduct.appendingPathComponent("Contents/MacOS/Widget").path, [])
        for (output, app, hasPreview) in [(baseline, parent, false), (augmented, staged, true)] {
            let result = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
            #expect(result["hostValue"] as? Int == 18)
            if hasPreview { #expect(result["previewValue"] as? Int == 21) }
            else { #expect(result["previewValue"] is NSNull) }
            for key in ["main", "NativeWidgetToken"] {
                let bundle = try #require(result[key] as? [String: Any])
                #expect(bundle["identifier"] as? String == "dev.lynnswap.Widget")
                #expect(bundle["path"] as? String == app.appendingPathComponent("Contents/PlugIns/Widget.appex").resolvingSymlinksInPath().path)
                #expect(bundle["resource"] as? String == "Widget resource")
            }
            let existingBundle = try #require(result["NativeExistingToken"] as? [String: Any])
            #expect(existingBundle["identifier"] as? String == "dev.lynnswap.Existing")
            #expect(existingBundle["path"] as? String == app.appendingPathComponent("Contents/Frameworks/Existing.framework").resolvingSymlinksInPath().path)
            #expect(existingBundle["resource"] as? String == "Existing resource")
            if hasPreview {
                let previewBundle = try #require(result["NativePreviewOnlyToken"] as? [String: Any])
                #expect(previewBundle["identifier"] as? String == "dev.lynnswap.PreviewOnly")
                #expect(previewBundle["resource"] as? String == "PreviewOnly resource")
                let path = try #require(previewBundle["path"] as? String)
                var relationship: FileManager.URLRelationship = .other
                try unsafe FileManager.default.getRelationship(&relationship,
                    ofDirectoryAt: app.appendingPathComponent("Contents/Frameworks/PreviewDependencies"), toItemAt: URL(filePath: path))
                #expect(relationship == .contains)
            } else { #expect(result["NativePreviewOnlyToken"] == nil) }
        }
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", stagedImage.path])
        #expect(symbols.contains("_static_preview_value"))
        #expect(!NativePreviewStaging.registryNames(in: symbols).isEmpty)
        #expect(try NativePreviewBinary.dynamicLibrary(at: stagedImage)?.identifier == "@rpath/Widget.debug.dylib")
        #expect(try NativePreviewBinary.matches(executable, stagedProduct.appendingPathComponent("Contents/MacOS/Widget")))
        for bundle in [stagedProduct, staged] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
            let output = try await process.run("/usr/bin/codesign", ["-d", "--entitlements", ":-", bundle.path])
            let preserved = try #require(unsafe PropertyListSerialization.propertyList(from: Data(output.utf8), format: nil) as? [String: Any])
            #expect(preserved["com.apple.security.get-task-allow"] as? Bool == true)
        }
        for (file, original) in zip(protectedFiles, originalBytes) { #expect(try Data(contentsOf: file) == original, "\(file.path)") }
    }

    @Test func staticFrameworkSidecarRetainsCodeAndStagesItsDynamicDependency() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Framework's folder \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let framework = root.appendingPathComponent("FixtureKit.framework")
        let binary = framework.appendingPathComponent("FixtureKit")
        let resources = framework.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.StaticFixtureKit",
            "CFBundleExecutable": "FixtureKit", "CFBundlePackageType": "FMWK"], format: .binary, options: 0)
            .write(to: resources.appendingPathComponent("Info.plist"))
        try Data("static resource".utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        let support = root.appendingPathComponent("Vendor/libSupport.dylib")
        try await compilePreviewLibrary(at: support, value: 21, platform: .macOS, installName: "@rpath/libSupport.dylib")
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", support.path])
        let frameworkSearchPath = root.appendingPathComponent("FrameworkVendor")
        let dependency = frameworkSearchPath.appendingPathComponent("Dependency.framework")
        let dependencyBinary = dependency.appendingPathComponent("Dependency")
        let dependencyModule = dependency.appendingPathComponent("Modules/Dependency.swiftmodule")
        try FileManager.default.createDirectory(at: dependencyModule, withIntermediateDirectories: true)
        let dependencyResources = dependency.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: dependencyResources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.Dependency",
            "CFBundleExecutable": "Dependency", "CFBundlePackageType": "FMWK"], format: .binary, options: 0)
            .write(to: dependencyResources.appendingPathComponent("Info.plist"))
        let dependencyCode = root.appendingPathComponent("Dependency.swift")
        try Data("public func dependencyValue() -> Int32 { 10 }".utf8).write(to: dependencyCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "swiftc", "-emit-library", "-emit-module",
            "-module-name", "Dependency", "-target", NativePreviewPlatform.macOS.triple, dependencyCode.path,
            "-emit-module-path", dependencyModule.appendingPathComponent("arm64-apple-macos.swiftmodule").path,
            "-Xlinker", "-install_name", "-Xlinker", "@rpath/Dependency.framework/Dependency", "-o", dependencyBinary.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", dependency.path])
        let staticCode = root.appendingPathComponent("StaticDependency.cpp")
        let staticObject = root.appendingPathComponent("StaticDependency.o")
        let staticFramework = frameworkSearchPath.appendingPathComponent("StaticDependency.framework")
        let staticModule = staticFramework.appendingPathComponent("Modules/StaticDependency.swiftmodule")
        try FileManager.default.createDirectory(at: staticModule, withIntermediateDirectories: true)
        let staticArchive = staticFramework.appendingPathComponent("StaticDependency")
        try Data("""
        #include <string>
        extern "C" int archive_dependency_value(void) { return (int)std::string("x").size(); }
        """.utf8).write(to: staticCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang++", "-target", NativePreviewPlatform.macOS.triple,
            "-fsanitize=address", "-c", staticCode.path, "-o", staticObject.path])
        let staticSwiftCode = root.appendingPathComponent("StaticDependency.swift")
        let staticSwiftObject = root.appendingPathComponent("StaticDependencySwift.o")
        try Data("""
        @_silgen_name("archive_dependency_value") func archiveValue() -> Int32
        public func staticDependencyValue() -> Int32 { archiveValue() }
        """.utf8).write(to: staticSwiftCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "swiftc", "-parse-as-library", "-c", "-emit-module",
            "-module-name", "StaticDependency", "-target", NativePreviewPlatform.macOS.triple, staticSwiftCode.path,
            "-emit-module-path", staticModule.appendingPathComponent("arm64-apple-macos.swiftmodule").path,
            "-o", staticSwiftObject.path])
        try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", staticObject.path, staticSwiftObject.path,
            "-o", staticArchive.path])
        let code = root.appendingPathComponent("StaticSource.c")
        let object = root.appendingPathComponent("StaticSource.o")
        // Model the compiler autolink directives that survive in a static archive until its final image is linked.
        try Data("""
        __asm__(".linker_option \\\"-lSupport\\\"");
        int main(void) { return 91; }
        """.utf8).write(to: code)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-target", NativePreviewPlatform.macOS.triple,
            "-c", code.path, "-o", object.path])
        let swiftCode = root.appendingPathComponent("StaticSource.swift")
        let swiftObject = root.appendingPathComponent("StaticSwiftSource.o")
        try Data("""
        import Foundation
        import Dependency
        import StaticDependency
        @objc(StaticResourceToken) public final class StaticResourceToken: NSObject {}
        @_silgen_name("preview_fixture_value") func supportValue() -> Int32
        @_cdecl("static_preview_value") public func staticPreviewValue() -> Int32 {
            dependencyValue() + supportValue() + staticDependencyValue()
        }
        """.utf8).write(to: swiftCode)
        let compileCommand = ["swiftc", "-parse-as-library", "-c", "-target", NativePreviewPlatform.macOS.triple,
            "-F", frameworkSearchPath.path, swiftCode.path, "-o", swiftObject.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + compileCommand)
        // Xcode's archive command keeps its Products -L but has no framework link step or -F.
        let command = ["libtool", "-static", "-L" + root.path, "-L" + support.deletingLastPathComponent().path,
            object.path, swiftObject.path, staticArchive.path,
            "-o", binary.path]
        try await previewBinaryOutput("/usr/bin/xcrun", command)
        let target = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: command,
            linkerWorkingDirectory: root.path, objects: [(object, [code])], debugDylibEnabled: false, isRunnable: false,
            compilerCommand: .init(arguments: compileCommand, workingDirectory: root), enableAddressSanitizer: true)
        let additionalInputs = try NativePreviewStaging.staticLinkInputs(for: [target])
        #expect(!additionalInputs.files.contains(staticArchive))
        let original = try Data(contentsOf: binary)
        let originalSupport = try Data(contentsOf: support)
        let originalDependency = try Data(contentsOf: dependencyBinary)
        let originalStaticDependency = try Data(contentsOf: staticArchive)
        let helper = root.appendingPathComponent("Helper")
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loader = root.appendingPathComponent("Loader.m")
        try Data("""
        #import <Foundation/Foundation.h>
        #include <dlfcn.h>
        #include <objc/runtime.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        int main(int argc, char **argv) {
            @autoreleasepool {
                if (!dlsym(RTLD_DEFAULT, "__asan_init") || !getenv("ASAN_OPTIONS") ||
                    strcmp(getenv("ASAN_OPTIONS"), "color=never:external_symbolizer_path='':abort_on_error=1")) return 2;
                void *image = dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL);
                if (!image) { fputs(dlerror(), stderr); return 1; }
                int (*value)(void) = dlsym(image, "static_preview_value");
                if (!value) { fputs(dlerror(), stderr); return 1; }
                Class token = NSClassFromString(@"StaticResourceToken");
                if (!token) { fputs("Source class was not loaded", stderr); return 1; }
                NSBundle *owner = [NSBundle bundleForClass:token];
                NSDictionary *record = @{
                    @"value": @(value()),
                    @"ownerURL": owner.bundleURL.path,
                    @"ownerIdentifier": owner.bundleIdentifier ?: NSNull.null,
                    @"markerURL": [owner URLForResource:@"Marker" withExtension:@"txt"].path ?: NSNull.null,
                    @"mainIdentifier": NSBundle.mainBundle.bundleIdentifier ?: NSNull.null,
                    @"mainURL": NSBundle.mainBundle.bundleURL.path,
                    @"imagePath": [NSString stringWithUTF8String:class_getImageName(token)]
                };
                NSData *data = [NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
                fwrite(data.bytes, 1, data.length, stdout);
                return 0;
            }
        }
        """.utf8).write(to: loader)
        let executable = helper.appendingPathComponent("XcodeMCPPreviewRenderer")
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-arch", "arm64", "-fobjc-arc",
            "-framework", "Foundation", loader.path, "-o", executable.path])
        let helperBytes = try Data(contentsOf: executable)
        let app = root.appendingPathComponent("Staged/Preview.app")
        let agent = try previewAgent(in: root, helper: helper)
        try FileManager.default.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: false)
        let products = try NativePreviewStaging.prepareApp(product: agent, sourceProduct: framework, helper: helper, app: app, platform: .macOS,
            staticProduct: true)
        let developer = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developer)), artifacts: root)
        let linked = try await NativePreviewStaging.linkStaticProduct(target, in: app, products: products, platform: .macOS, process: process)
        let image = linked.url
        let runtime = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang",
            "-print-file-name=libclang_rt.asan_osx_dynamic.dylib"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let nativeEnvironment = [
            "ASAN_OPTIONS": "color=never:external_symbolizer_path='':abort_on_error=1",
            "DYLD_INSERT_LIBRARIES": runtime,
        ]
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: [target], targets: [target], platform: .macOS,
            in: products, linkedImages: [try #require(target.outputURL).resolvingSymlinksInPath(): linked], environment: nativeEnvironment)
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: products)
        let libraries = try NativePreviewStaging.registryLibraries(in: app, previewLibraries: [image], products: products)
        #expect(libraries.contains { $0.lastPathComponent == dependencyBinary.lastPathComponent })
        _ = try NativePreviewBinary.previewSymbols(in: libraries)
        let paths = try NativePreviewStaging.libraryPaths(in: app, previewLibraries: [image], registryLibraries: libraries,
            sourceOutput: image, products: products)
        #expect(paths == ["../Products/" + products.lastPathComponent + "/XcodeMCPPreviewSource.dylib"])
        #expect(try NativePreviewStaging.programLibraries(previewLibraries: libraries, output: image) == [image.resolvingSymlinksInPath()])
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", image.path]).split(whereSeparator: \.isNewline)
        #expect(symbols.contains("_static_preview_value"))
        #expect(symbols.contains("_main"))
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies, in: products, process: process)
        let stagedExecutable = NativePreviewPlatform.macOS.executableDirectory(in: app).appendingPathComponent(executable.lastPathComponent)
        let helperIdentifier = try #require(Bundle(url: agent)?.bundleIdentifier)
        let text = try await process.run(stagedExecutable.path, [app.appendingPathComponent(paths[0]).path], environment: nativeEnvironment)
        let record = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(record["value"] as? Int == 32)
        #expect(record["ownerIdentifier"] is NSNull)
        #expect(record["markerURL"] is NSNull)
        let ownerURL = URL(filePath: try #require(record["ownerURL"] as? String))
        #expect(ownerURL.resolvingSymlinksInPath().path == products.resolvingSymlinksInPath().path)
        #expect(record["mainIdentifier"] as? String == helperIdentifier)
        let mainURL = URL(filePath: try #require(record["mainURL"] as? String))
        #expect(mainURL.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path)
        let imageURL = URL(filePath: try #require(record["imagePath"] as? String))
        #expect(imageURL.resolvingSymlinksInPath().path == image.resolvingSymlinksInPath().path)
        #expect(try Data(contentsOf: stagedExecutable) == helperBytes)
        #expect(try Data(contentsOf: binary) == original)
        #expect(try Data(contentsOf: support) == originalSupport)
        #expect(try Data(contentsOf: dependencyBinary) == originalDependency)
        #expect(try Data(contentsOf: staticArchive) == originalStaticDependency)
        let stagedFramework = products.appendingPathComponent(framework.lastPathComponent)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--strict", image.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--strict", stagedFramework.path])
        #expect(try Data(contentsOf: stagedFramework.appendingPathComponent("FixtureKit")) == original)
        #expect(try String(contentsOf: stagedFramework.appendingPathComponent("Resources/Marker.txt"), encoding: .utf8) == "static resource")

        let installedApp = root.appendingPathComponent("Installed/Preview.app")
        try FileManager.default.createDirectory(at: installedApp.deletingLastPathComponent(), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: app, to: installedApp)
        try FileManager.default.copyItem(at: products.deletingLastPathComponent(),
            to: installedApp.deletingLastPathComponent().appendingPathComponent("Products"))
        try NativePreviewStaging.removeStagedApp(app)
        let installedExecutable = NativePreviewPlatform.macOS.executableDirectory(in: installedApp).appendingPathComponent(executable.lastPathComponent)
        let installedText = try await process.run(installedExecutable.path,
            [installedApp.appendingPathComponent(paths[0]).path], environment: nativeEnvironment)
        let installed = try #require(JSONSerialization.jsonObject(with: Data(installedText.utf8)) as? [String: Any])
        #expect(installed["value"] as? Int == 32)
        #expect(installed["ownerIdentifier"] is NSNull)
        #expect(installed["mainIdentifier"] as? String == helperIdentifier)
        let installedOwner = URL(filePath: try #require(installed["ownerURL"] as? String))
        #expect(installedOwner.resolvingSymlinksInPath().path == installedApp.deletingLastPathComponent()
            .appendingPathComponent("Products/" + products.lastPathComponent).resolvingSymlinksInPath().path)
        #expect(!FileManager.default.fileExists(atPath: products.deletingLastPathComponent().path))
        let rebuiltFramework = root.appendingPathComponent("OtherDestination/FixtureKit.framework")
        try FileManager.default.createDirectory(at: rebuiltFramework.deletingLastPathComponent(), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: framework, to: rebuiltFramework)
        let refreshedProducts = try NativePreviewStaging.prepareApp(product: agent, sourceProduct: rebuiltFramework, helper: helper, app: app, platform: .macOS,
            staticProduct: true)
        #expect(!FileManager.default.fileExists(atPath: image.path))
        #expect(try Data(contentsOf: refreshedProducts.appendingPathComponent("FixtureKit.framework/FixtureKit")) == original)
    }

    enum ArchiveLinkKind: CaseIterable {
        case dynamicDependency, objectDependency, hostedObject
    }

    @Test(arguments: ArchiveLinkKind.allCases)
    func staticProductsRetainArchiveMembersNeededByTheirClients(kind: ArchiveLinkKind) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let products = root.appendingPathComponent("Staged/Products")
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        let baseDependency = root.appendingPathComponent("BaseDependency.o")
        let baseSource = root.appendingPathComponent("BaseSource.o")
        let dependencyObject = root.appendingPathComponent("Dependency-part.o")
        let sourceObject = root.appendingPathComponent("Source-part.o")
        for (object, body) in [
            (baseDependency, "int base_dependency_value(void) { return 4; }"),
            (baseSource, "int base_source_value(void) { return 7; }"),
            (dependencyObject, "extern int base_dependency_value(void); int dependency_value(void) { return base_dependency_value(); }"),
            (sourceObject, "extern int base_source_value(void), dependency_value(void); int source_value(void) { return base_source_value() + dependency_value(); }"),
        ] {
            let code = object.appendingPathExtension("c")
            try Data(body.utf8).write(to: code)
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-target",
                NativePreviewPlatform.macOS.triple, "-c", code.path, "-o", object.path])
        }
        let archive = root.appendingPathComponent("Base.a")
        let archiveCommand = ["libtool", "-static", baseDependency.path, baseSource.path, "-o", archive.path]
        try await previewBinaryOutput("/usr/bin/xcrun", archiveCommand)
        let base = NativePreviewBuild.Target(moduleName: "Base", buildableName: "Base.a", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: archiveCommand, linkerWorkingDirectory: root.path,
            objects: [(baseDependency, []), (baseSource, [])], debugDylibEnabled: false, isRunnable: false)
        let dynamicDependency = kind == .dynamicDependency
        let dependencyOutput = root.appendingPathComponent(dynamicDependency ? "Dependency.dylib" : "Dependency.o")
        let dependencyCommand = ["clang", "-target", NativePreviewPlatform.macOS.triple]
            + (dynamicDependency ? ["-dynamiclib"] : ["-r", "-nostdlib"])
            + [dependencyObject.path, archive.path, "-o", dependencyOutput.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + dependencyCommand)
        let dependency = NativePreviewBuild.Target(moduleName: "Dependency", buildableName: dependencyOutput.lastPathComponent,
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: dependencyCommand,
            linkerWorkingDirectory: root.path, objects: [(dependencyObject, [dependencyObject.appendingPathExtension("c")])],
            debugDylibEnabled: false, isRunnable: false, dependencies: kind == .hostedObject ? [] : [base])
        let sourceOutput = root.appendingPathComponent("Source.o")
        let fileList = root.appendingPathComponent("Source.LinkFileList")
        try (sourceObject.path + "\n").write(to: fileList, atomically: true, encoding: .utf8)
        let sourceCommand = ["clang", "-r", "-nostdlib", "-target", NativePreviewPlatform.macOS.triple,
            "-filelist", fileList.path, "-o", sourceOutput.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + sourceCommand)
        let source = NativePreviewBuild.Target(moduleName: "Source", buildableName: "Source.o", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: sourceCommand, linkerWorkingDirectory: root.path,
            objects: [(sourceObject, [sourceObject.appendingPathExtension("c")])],
            debugDylibEnabled: false, isRunnable: false, dependencies: [base, dependency])
        let installation = try await previewInstallation()
        let process = NativePreviewProcess(installation: installation, artifacts: root)
        let selectedSource: NativePreviewBuild.Target
        let selectedHost: NativePreviewBuild.Target?
        if kind == .hostedObject {
            let hostOutput = root.appendingPathComponent("Host.app/Contents/MacOS/Host.debug.dylib")
            try FileManager.default.createDirectory(at: hostOutput.deletingLastPathComponent(), withIntermediateDirectories: true)
            let compiler = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "clang"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let command = [compiler, "-dynamiclib", "-target", NativePreviewPlatform.macOS.triple, "-isysroot", sdk,
                sourceOutput.path, dependencyOutput.path, archive.path, "-o", hostOutput.path]
            _ = try await process.run(command[0], Array(command.dropFirst()))
            let host = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.app", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: command, linkerWorkingDirectory: root.path,
                objects: [(sourceObject, [])], debugDylibEnabled: true, isRunnable: true)
            let selection = try NativePreviewStaging.selectTarget([dependency, host], source: dependencyObject.appendingPathExtension("c"), platform: .macOS)
            #expect(selection.source.outputURL == dependencyOutput)
            #expect(selection.host.outputURL == hostOutput)
            selectedSource = selection.source
            selectedHost = selection.host
        } else {
            selectedSource = source
            selectedHost = nil
        }
        let image = try await NativePreviewStaging.linkStaticProduct(selectedSource, host: selectedHost,
            in: root.appendingPathComponent("Staged/Preview.app"),
            products: products, platform: .macOS, process: process)
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-jU", image.url.path]).split(whereSeparator: \.isNewline)
        #expect(symbols.contains("_base_source_value"))
    }

    enum HostlessPackageKind: CaseIterable {
        case automatic, dynamicDependency, dynamicSource, staticFrameworkDependency
    }

    @Test(arguments: HostlessPackageKind.allCases)
    func hostlessPackageObjectsRetainTheirAgentAndResourceOwners(kind: HostlessPackageKind) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeProducts = root.appendingPathComponent("Build/Products/Debug")
        try FileManager.default.createDirectory(at: nativeProducts, withIntermediateDirectories: true)
        let installation = try await previewInstallation()
        var targets: [NativePreviewBuild.Target] = []
        var resourceURLs: [URL] = []
        let frameworkSupport = kind != .automatic
        let privateSupport = root.appendingPathComponent("Private/libPrivateSupport.dylib")
        if frameworkSupport {
            try await compilePreviewLibrary(at: privateSupport, value: 7, platform: .macOS, installName: privateSupport.path)
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", privateSupport.path])
        }
        for name in ["Source", "Support"] {
            let framework = frameworkSupport && name == "Support"
            let dynamic = framework && kind != .staticFrameworkDependency
            let source = root.appendingPathComponent(name + ".swift")
            let object = root.appendingPathComponent(name + "-part.o")
            let output = nativeProducts.appendingPathComponent(framework
                ? "PackageFrameworks/Support.framework/Versions/A/Support" : name + ".o")
            let body = name == "Source"
                ? "@_silgen_name(\"support_value\") func supportValue() -> Int32\n@_cdecl(\"source_value\") public func value() -> Int32 { supportValue() + 3 }"
                : framework
                    ? "@_silgen_name(\"preview_fixture_value\") func privateValue() -> Int32\n@_cdecl(\"support_value\") public func value() -> Int32 { privateValue() }"
                    : "@_cdecl(\"support_value\") public func value() -> Int32 { 7 }"
            try Data("""
            import Foundation
            @objc(Hostless\(name)Token) public final class Token: NSObject {
                @objc public static func moduleBundle() -> Bundle { .module }
            }
            extension Bundle {
                static let module: Bundle = {
                    let override = ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_PATH"].map { URL(fileURLWithPath: $0) }
                    let candidates = [override, Bundle.main.resourceURL, Bundle(for: Token.self).resourceURL, Bundle.main.bundleURL]
                    for candidate in candidates {
                        if let candidate, let bundle = Bundle(url: candidate.appendingPathComponent("\(name)Resources.bundle")) {
                            return bundle
                        }
                    }
                    fatalError("Missing \(name)Resources.bundle")
                }()
            }
            \(body)
            """.utf8).write(to: source)
            let compile = ["swiftc", "-parse-as-library", "-c", "-module-name", name, "-target",
                NativePreviewPlatform.macOS.triple, source.path, "-o", object.path]
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + compile)
            let fileList = root.appendingPathComponent(name + ".LinkFileList")
            try (object.path + "\n").write(to: fileList, atomically: true, encoding: .utf8)
            let link: [String]
            if framework {
                let resources = output.deletingLastPathComponent().appendingPathComponent("Resources")
                try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
                try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.DynamicSupport",
                    "CFBundleExecutable": "Support", "CFBundlePackageType": "FMWK"], format: .binary, options: 0)
                    .write(to: resources.appendingPathComponent("Info.plist"))
                let framework = output.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
                try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Support").path, withDestinationPath: "Versions/Current/Support")
                try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Resources").path, withDestinationPath: "Versions/Current/Resources")
                link = dynamic
                    ? ["swiftc", "-emit-library", "-target", NativePreviewPlatform.macOS.triple, object.path, privateSupport.path,
                        "-Xlinker", "-install_name", "-Xlinker", "@rpath/Support.framework/Versions/A/Support", "-o", output.path]
                    : ["libtool", "-static", "-filelist", fileList.path, "-o", output.path]
            } else {
                link = ["clang", "-r", "-nostdlib", "-target", NativePreviewPlatform.macOS.triple,
                    "-filelist", fileList.path, "-o", output.path]
            }
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + link)
            var target = NativePreviewBuild.Target(moduleName: name, buildableName: name, sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: link, linkerWorkingDirectory: root.path,
                objects: [(object, [source])], debugDylibEnabled: false, isRunnable: false,
                compilerCommand: .init(arguments: compile, workingDirectory: root), isDynamicPackageProduct: dynamic)
            try await target.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
            targets.append(target)
            let resource = nativeProducts.appendingPathComponent(name + "Resources.bundle")
            let resources = resource.appendingPathComponent("Contents/Resources")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap." + name + ".resources",
                "CFBundlePackageType": "BNDL"], format: .binary, options: 0).write(to: resource.appendingPathComponent("Contents/Info.plist"))
            try Data((name + " resource").utf8).write(to: resources.appendingPathComponent("Marker.txt"))
            resourceURLs.append(resource)
        }
        if frameworkSupport {
            let source = NSObject(), support = NSObject(), library = NSObject()
            let dependencies = [ObjectIdentifier(source): [support], ObjectIdentifier(support): [library]]
            let privateTarget = NativePreviewBuild.Target(moduleName: nil, buildableName: "PrivateSupport", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: ["clang", "-dynamiclib", "-o", privateSupport.path],
                linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: false)
            if kind == .staticFrameworkDependency { targets[1].dependencies = [privateTarget] }
            let inputs = try NativePreviewBuild.linkDependencies(for: source, dependencies: dependencies,
                jitBuildables: [ObjectIdentifier(support)], targets: [ObjectIdentifier(support): targets[1], ObjectIdentifier(library): privateTarget],
                forSnippet: true)
            #expect(inputs.compactMap(\.outputURL).contains(privateSupport) == (kind == .staticFrameworkDependency))
        }
        targets[0].dependencies = [targets[1]]
        targets[0].resourceURLs = resourceURLs
        var roots = kind == .dynamicDependency || kind == .staticFrameworkDependency ? targets : [targets[0]]
        if kind == .dynamicSource {
            let output = nativeProducts.appendingPathComponent("PackageFrameworks/Source.framework/Source")
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            let sourceObject = try #require(targets[0].outputURL)
            let support = try #require(targets[1].outputURL)
            let link = ["swiftc", "-emit-library", "-target", NativePreviewPlatform.macOS.triple,
                sourceObject.path, support.path, "-Xlinker", "-install_name", "-Xlinker", "@rpath/Source.framework/Source", "-o", output.path]
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + link)
            var sourceProduct = NativePreviewBuild.Target(moduleName: "Source", buildableName: "Source.framework", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: link, linkerWorkingDirectory: root.path,
                objects: [(sourceObject, [])], debugDylibEnabled: false, isRunnable: false,
                isDynamicPackageProduct: true, dependencies: targets, resourceURLs: resourceURLs)
            try await sourceProduct.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
            roots = [sourceProduct]
            targets.append(sourceProduct)
        }
        roots[0].containsPreviewSource = true
        let source = root.appendingPathComponent("Source.swift")
        let selection = try NativePreviewStaging.selectTarget(targets, source: source, platform: .macOS)
        #expect(selection.source.outputURL == selection.host.outputURL)
        let originalFiles = try targets.map { try #require($0.outputURL) } + (frameworkSupport ? [privateSupport] : [])
        let original = try originalFiles.map { try Data(contentsOf: $0) }
        let helper = root.appendingPathComponent("Helper")
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loader = root.appendingPathComponent("Loader.m")
        try Data("""
        #import <Foundation/Foundation.h>
        #import <objc/runtime.h>
        #include <dlfcn.h>
        #include <stdio.h>
        @interface NSObject (ModuleProbe)
        + (NSBundle *)moduleBundle;
        @end
        int main(int argc, char **argv) {
            @autoreleasepool {
                for (int i = 1; i < argc; i++) {
                    if (!dlopen(argv[i], RTLD_NOW | RTLD_GLOBAL)) { fputs(dlerror(), stderr); return 1; }
                }
                int (*value)(void) = dlsym(RTLD_DEFAULT, "source_value");
                if (!value) { fputs(dlerror(), stderr); return 1; }
                NSMutableDictionary *result = [@{@"value": @(value()), @"main": NSBundle.mainBundle.bundleIdentifier,
                    @"mainName": NSBundle.mainBundle.bundleURL.lastPathComponent} mutableCopy];
                for (NSString *name in @[@"Source", @"Support"]) {
                    Class token = NSClassFromString([NSString stringWithFormat:@"Hostless%@Token", name]);
                    if (!token) return 2;
                    NSBundle *owner = [NSBundle bundleForClass:token];
                    NSBundle *module = [(id)token moduleBundle];
                    NSString *marker = [NSString stringWithContentsOfURL:[module URLForResource:@"Marker" withExtension:@"txt"]
                        encoding:NSUTF8StringEncoding error:nil];
                    result[name] = @{@"owner": owner.bundleURL.path, @"identifier": owner.bundleIdentifier ?: NSNull.null,
                        @"module": module.bundleIdentifier ?: NSNull.null, @"marker": marker ?: NSNull.null,
                        @"image": @(class_getImageName(token))};
                }
                NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
                fwrite(data.bytes, 1, data.length, stdout);
                return 0;
            }
        }
        """.utf8).write(to: loader)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-arch", "arm64", "-fobjc-arc",
            "-framework", "Foundation", loader.path, "-o", helper.appendingPathComponent("XcodeMCPPreviewRenderer").path])
        let agent = try previewAgent(in: root, helper: helper)
        let app = root.appendingPathComponent("Staged").appendingPathComponent(agent.lastPathComponent)
        try FileManager.default.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: false)
        let products = try NativePreviewStaging.prepareApp(product: agent, sourceProduct: selection.source.outputURL,
            helper: helper, app: app, platform: .macOS, staticProduct: true, resourceURLs: selection.source.resourceURLs)
        let process = NativePreviewProcess(installation: installation, artifacts: root)
        let images = try await NativePreviewStaging.linkStaticProducts(for: roots, in: app, products: products,
            platform: .macOS, process: process)
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: roots, targets: targets, platform: .macOS,
            in: products, agentApp: app, linkedImages: images)
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: products)
        let libraries = dependencies.rootLibraries.map { products.appendingPathComponent($0) }
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies, in: products, process: process)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        let executable = NativePreviewPlatform.macOS.executableDirectory(in: app).appendingPathComponent("XcodeMCPPreviewRenderer")
        let text = try await process.run(executable.path, libraries.map(\.path), environment: ["PACKAGE_RESOURCE_BUNDLE_PATH": products.path])
        let result = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(result["value"] as? Int == 10)
        #expect(result["main"] as? String == Bundle(url: agent)?.bundleIdentifier)
        #expect(result["mainName"] as? String == agent.lastPathComponent)
        for name in ["Source", "Support"] {
            let record = try #require(result[name] as? [String: Any])
            let agentOwned = (kind == .dynamicSource && name == "Source") || (kind == .dynamicDependency && name == "Support")
            let loadedImage = URL(filePath: try #require(record["image"] as? String)).resolvingSymlinksInPath()
            if agentOwned {
                #expect(record["owner"] as? String == app.resolvingSymlinksInPath().path)
                #expect(record["identifier"] as? String == Bundle(url: agent)?.bundleIdentifier)
                #expect(loadedImage.deletingLastPathComponent() == executable.deletingLastPathComponent().resolvingSymlinksInPath())
                #expect(libraries.map { $0.resolvingSymlinksInPath() }.contains(loadedImage))
            } else if kind == .dynamicSource {
                #expect(record["identifier"] as? String == "dev.lynnswap.DynamicSupport")
                #expect(URL(filePath: try #require(record["owner"] as? String)).lastPathComponent == "Support.framework")
            } else {
                #expect(record["owner"] as? String == products.resolvingSymlinksInPath().path)
                #expect(record["identifier"] is NSNull)
                let owner = kind == .staticFrameworkDependency && name == "Support" ? targets[1] : selection.source
                let ownerOutput = try #require(owner.outputURL).resolvingSymlinksInPath()
                #expect(loadedImage == images[ownerOutput]?.url.resolvingSymlinksInPath())
            }
            #expect(record["module"] as? String == "dev.lynnswap." + name + ".resources")
            #expect(record["marker"] as? String == name + " resource")
        }
        let sourceRecord = try #require(result["Source"] as? [String: Any])
        let sourceImage = URL(filePath: try #require(sourceRecord["image"] as? String)).resolvingSymlinksInPath()
        #expect(try NativePreviewBinary.dynamicLibrary(at: sourceImage)?.dependencies.contains(where: { $0.contains(privateSupport.lastPathComponent) }) == false)
        if kind == .staticFrameworkDependency {
            let supportRecord = try #require(result["Support"] as? [String: Any])
            let supportImage = URL(filePath: try #require(supportRecord["image"] as? String)).resolvingSymlinksInPath()
            #expect(sourceImage != supportImage)
            #expect(libraries.map { $0.resolvingSymlinksInPath() } == [sourceImage, supportImage])
            let sourceSymbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-jU", sourceImage.path]).split(whereSeparator: \.isNewline)
            let supportSymbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-jU", supportImage.path]).split(whereSeparator: \.isNewline)
            #expect(sourceSymbols.contains("_source_value"))
            #expect(!sourceSymbols.contains("_support_value"))
            #expect(supportSymbols.contains("_support_value"))
            #expect(!supportSymbols.contains("_source_value"))
            #expect(try NativePreviewBinary.dynamicLibrary(at: sourceImage)?.dependencies.contains(where: { $0.contains(supportImage.lastPathComponent) }) == true)
            #expect(try NativePreviewBinary.dynamicLibrary(at: supportImage)?.dependencies.contains(where: { $0.contains(privateSupport.lastPathComponent) }) == true)
        }
        #expect(try originalFiles.map { try Data(contentsOf: $0) } == original)
    }

    @Test func catalystStaticFrameworkUsesItsSDKFrameworks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let platform = NativePreviewPlatform.catalyst
        let framework = root.appendingPathComponent("FixtureKit.framework")
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        let binary = framework.appendingPathComponent("FixtureKit")
        let code = root.appendingPathComponent("FixtureRepresentable.swift")
        let object = root.appendingPathComponent("FixtureRepresentable.o")
        try Data("""
        import SwiftUI
        import UIKit
        public struct FixtureRepresentable: UIViewRepresentable {
            public init() {}
            public func makeUIView(context: Context) -> UIView { UIView() }
            public func updateUIView(_ view: UIView, context: Context) {}
        }
        """.utf8).write(to: code)
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", platform.sdk, "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let support = URL(filePath: sdk).appendingPathComponent("System/iOSSupport")
        let compileCommand = ["swiftc", "-parse-as-library", "-c", "-target", platform.triple, "-sdk", sdk,
            "-Fsystem", support.appendingPathComponent("System/Library/Frameworks").path,
            "-I", support.appendingPathComponent("usr/include").path, code.path, "-o", object.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", platform.sdk] + compileCommand)
        let command = ["libtool", "-static", "-L" + root.path, object.path, "-o", binary.path]
        try await previewBinaryOutput("/usr/bin/xcrun", command)
        let target = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: sdk, sdkVariant: "iosmac", architecture: "arm64", linkCommandLine: command,
            linkerWorkingDirectory: root.path, objects: [(object, [code])], debugDylibEnabled: false, isRunnable: false,
            compilerCommand: .init(arguments: compileCommand, workingDirectory: root))
        let original = try Data(contentsOf: binary)
        let products = root.appendingPathComponent("Staged/Products/Debug")
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: framework, to: products.appendingPathComponent(framework.lastPathComponent))
        let developer = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developer)), artifacts: root)
        let image = try await NativePreviewStaging.linkStaticProduct(target, in: root.appendingPathComponent("Staged/Preview.app"),
            products: products, platform: platform, process: process).url
        let linked = try #require(try NativePreviewBinary.dynamicLibrary(at: image))
        #expect(linked.dependencies.contains { $0.contains("/iOSSupport/") && $0.contains("/SwiftUI.framework/") })
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", image.path])
        #expect(symbols.contains("FixtureRepresentable"))
        #expect(try Data(contentsOf: binary) == original)
    }

    @Test(arguments: [NativePreviewPlatform.iOS, .macOS])
    func stagedFrameworkRetainsItsOwnBundleAndResources(platform: NativePreviewPlatform) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let framework = root.appendingPathComponent("FixtureKit.framework")
        let resources = platform == .macOS ? framework.appendingPathComponent("Versions/A/Resources") : framework
        let relativeBinary = platform == .macOS ? "Versions/A/FixtureKit" : "FixtureKit"
        let binary = framework.appendingPathComponent(relativeBinary)
        let helper = root.appendingPathComponent("Helper")
        let app = root.appendingPathComponent("Preview.app")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        try await compilePreviewLibrary(at: binary, platform: platform)
        if platform == .macOS {
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Resources").path, withDestinationPath: "Versions/Current/Resources")
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("FixtureKit").path, withDestinationPath: "Versions/Current/FixtureKit")
        }
        let identifier = "dev.lynnswap.FixtureKit"
        let info = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "FixtureKit", "CFBundleName": "FixtureKit",
                    "CFBundleDisplayName": "Framework", "CFBundlePackageType": "FMWK"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: resources.appendingPathComponent("Info.plist"))
        try Data("framework resource".utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        let localization = resources.appendingPathComponent("ja.lproj")
        try FileManager.default.createDirectory(at: localization, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleDisplayName": "Framework JA"], format: .xml, options: 0)
            .write(to: localization.appendingPathComponent("InfoPlist.strings"))
        try Data("renderer".utf8).write(to: helper.appendingPathComponent("XcodeMCPPreviewRenderer"))

        let agent = try previewAgent(in: root, helper: helper, platform: platform)
        try NativePreviewStaging.prepareApp(product: agent, sourceProduct: framework, helper: helper, app: app, platform: platform)

        let staged = platform.frameworksDirectory(in: app).appendingPathComponent("FixtureKit.framework")
        let bundle = try #require(Bundle(url: staged))
        #expect(bundle.bundleIdentifier == identifier)
        let marker = try #require(bundle.url(forResource: "Marker", withExtension: "txt"))
        #expect(try String(contentsOf: marker, encoding: .utf8) == "framework resource")
        #expect(Bundle(url: app)?.bundleIdentifier == Bundle(url: agent)?.bundleIdentifier)
        let expectedFamilies: [Int]? = platform == .iOS ? [1, 2] : nil
        #expect(Bundle(url: app)?.infoDictionary?["UIDeviceFamily"] as? [Int] == expectedFamilies)
        #expect(Bundle(url: app)?.url(forResource: "Marker", withExtension: "txt") == nil)
        #expect(try NativePreviewStaging.appName(product: framework, containingApp: nil, localization: "ja-JP") == "Framework JA")
        #expect(try Data(contentsOf: platform.executableDirectory(in: app).appendingPathComponent("XcodeMCPPreviewRenderer")) == Data("renderer".utf8))
        let libraries = try NativePreviewStaging.registryLibraries(in: app, previewLibraries: [])
        let paths = try NativePreviewStaging.libraryPaths(in: app, previewLibraries: [], registryLibraries: libraries, sourceOutput: binary)
        #expect(paths == [String(staged.appendingPathComponent(relativeBinary).path.dropFirst(app.path.count + 1))])
        #expect(try String(contentsOf: resources.appendingPathComponent("Marker.txt"), encoding: .utf8) == "framework resource")
    }

    enum FrameworkDependencyKind: CaseIterable {
        case built, prebuilt, absoluteBuilt
    }

    @Test(arguments: FrameworkDependencyKind.allCases)
    func standaloneFrameworkStagesItsTransitiveDependencies(kind: FrameworkDependencyKind) async throws {
        let prebuilt = kind == .prebuilt
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let products = root.appendingPathComponent("Products")
        let source = products.appendingPathComponent("Feature.framework/Feature")
        let dependencyAlias = products.appendingPathComponent("Dependency.framework/Dependency")
        let dependency = prebuilt ? products.appendingPathComponent("Dependency.framework/Versions/A/Dependency") : dependencyAlias
        let otherDependency = root.appendingPathComponent("OtherProducts/Dependency.framework/Dependency")
        let library = (prebuilt ? products : root).appendingPathComponent("Support/libSupport.dylib")
        let absoluteSupport = products.appendingPathComponent("Vendor/libSupport.dylib")
        let leaf = products.appendingPathComponent("Vendor/libLeaf.dylib")
        let unrelated = products.appendingPathComponent("libUnrelated.dylib")
        for binary in [source, dependency, otherDependency] {
            let resources = binary.deletingLastPathComponent().appendingPathComponent("Resources")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": "dev.lynnswap." + binary.lastPathComponent,
                        "CFBundleExecutable": binary.lastPathComponent, "CFBundlePackageType": "FMWK"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: resources.appendingPathComponent("Info.plist"))
        }
        if prebuilt {
            let framework = dependencyAlias.deletingLastPathComponent()
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path,
                withDestinationPath: "A")
            try FileManager.default.createSymbolicLink(atPath: dependencyAlias.path, withDestinationPath: "Versions/Current/Dependency")
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Resources").path,
                withDestinationPath: "Versions/Current/Resources")
        }
        let marker = dependency.deletingLastPathComponent().appendingPathComponent("Resources/Marker.txt")
        try Data("dependency resource".utf8).write(to: marker)
        try Data("unrelated dependency resource".utf8)
            .write(to: otherDependency.deletingLastPathComponent().appendingPathComponent("Resources/Marker.txt"))
        let installed = root.appendingPathComponent("Install/libSupport.dylib")
        let libraryIdentifier = prebuilt ? "@loader_path/../../../Support/libSupport.dylib" : installed.path
        if prebuilt {
            try await compilePreviewLibrary(at: leaf, platform: .macOS, installName: "@rpath/libLeaf.dylib")
            try await compilePreviewLibrary(at: absoluteSupport, platform: .macOS, installName: absoluteSupport.path, libraries: [leaf])
        } else if kind == .absoluteBuilt {
            try await compilePreviewLibrary(at: installed, value: 13, platform: .macOS, installName: libraryIdentifier)
        }
        try await compilePreviewLibrary(at: library, platform: .macOS, installName: libraryIdentifier,
            libraries: prebuilt ? [absoluteSupport] : [])
        try await compilePreviewLibrary(at: unrelated, platform: .macOS, installName: "@rpath/libUnrelated.dylib")
        let sourceCode = root.appendingPathComponent("Feature.c")
        try Data("int dependency_value(void) { return 13; }\n".utf8).write(to: sourceCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-dynamiclib", "-target",
            NativePreviewPlatform.macOS.triple, sourceCode.path, "-install_name", "@rpath/Dependency.framework/Dependency",
            "-o", otherDependency.path])
        try Data("int dependency_value(void) { return 0; }\n".utf8).write(to: sourceCode)
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sdkAlias = root.appendingPathComponent("MacOSX.sdk")
        try FileManager.default.createSymbolicLink(at: sdkAlias, withDestinationURL: URL(filePath: sdk))
        let unexportedSymbols = root.appendingPathComponent("FrameworkDependencyUnexportedSymbols.txt")
        try Data().write(to: unexportedSymbols)
        var dependencyInputs = [sourceCode.path]
        let list = root.appendingPathComponent("Dependency.LinkFileList")
        if kind == .built {
            let object = root.appendingPathComponent("Dependency.o")
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-target", NativePreviewPlatform.macOS.triple,
                "-c", sourceCode.path, "-o", object.path])
            try Data("\(object.path)\n".utf8).write(to: list)
            dependencyInputs = ["-filelist", list.path, "-Xlinker", "-dependency_info", "-Xlinker", root.appendingPathComponent("Dependency.dat").path]
        }
        let dependencyLinkArguments = ["-dynamiclib", "-target", NativePreviewPlatform.macOS.triple] + dependencyInputs
            + ["-install_name", "@rpath/Dependency.framework/Dependency", "-o", dependency.path,
               "-L", library.deletingLastPathComponent().path, "-lSupport", "-Wl,-no_adhoc_codesign"]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang"] + dependencyLinkArguments)
        if kind == .built { try FileManager.default.removeItem(at: list) }
        // The indirect Support library provides preview_fixture_value at runtime.
        try Data("""
        extern int preview_fixture_value(void), dependency_value(void);
        int feature_value(void) { return dependency_value() + preview_fixture_value(); }
        """.utf8).write(to: sourceCode)
        let lookup = prebuilt ? ["-Wl,-U,_preview_fixture_value"] : ["-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup"]
        // The two frameworks share an install name. The run path selects
        // the implementation and resources, even when -F selected the other.
        let linkDirectory = kind == .built ? root.appendingPathComponent("OtherProducts") : products
        // Reserve room for changing the staged copy's dependency references.
        let sourceLinkArguments = ["-dynamiclib", "-target", NativePreviewPlatform.macOS.triple,
            sourceCode.path, "-isysroot", sdkAlias.path, "-install_name", "@rpath/Feature.framework/Feature", "-o", source.path,
            "-Wl,-headerpad_max_install_names", "-Wl,-no_adhoc_codesign"]
            + lookup
            + ["-Xlinker", "-unexported_symbols_list", "-Xlinker", unexportedSymbols.path]
            + (prebuilt ? ["-Wl,-rpath,@loader_path/..", "-Wl,-rpath,@loader_path/../Vendor", dependencyAlias.path]
                : ["-F", linkDirectory.path, "-framework", "Dependency"])
            + (kind == .built ? ["-Wl,-rpath," + products.path] : [])
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang"] + sourceLinkArguments)
        let runtimeBinaries = [source, dependency, kind == .absoluteBuilt ? installed : library] + (prebuilt ? [absoluteSupport, leaf] : [])
        let originalBinaries = runtimeBinaries + (kind == .absoluteBuilt ? [library] : [])
        for binary in originalBinaries + [otherDependency] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", binary.path])
        }
        let original = try originalBinaries.map { try Data(contentsOf: $0) }
        func target(_ binary: URL, command: [String]? = nil) -> NativePreviewBuild.Target {
            NativePreviewBuild.Target(moduleName: binary.lastPathComponent, buildableName: binary.lastPathComponent,
                sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: command ?? ["-o", binary.path],
                linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: false)
        }
        let sourceTarget = NativePreviewBuild.Target(moduleName: "Feature", buildableName: "Feature.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: sourceLinkArguments,
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: false)
        var targets = prebuilt ? [sourceTarget] : [sourceTarget, target(otherDependency),
            target(dependency, command: dependencyLinkArguments), target(unrelated)]
        if kind == .absoluteBuilt { targets.append(target(library)) }
        let helper = root.appendingPathComponent("Helper")
        let app = root.appendingPathComponent("Preview.app")
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: [sourceTarget], targets: targets, platform: .macOS,
            in: NativePreviewPlatform.macOS.frameworksDirectory(in: app), sourceProduct: source.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loaderSource = root.appendingPathComponent("Loader.c")
        try Data("#include <dlfcn.h>\n#include <stdio.h>\nint main(int argc, char **argv) { if (dlopen(argv[1], RTLD_NOW)) return 0; fputs(dlerror(), stderr); return 1; }\n".utf8)
            .write(to: loaderSource)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-arch", "arm64", loaderSource.path,
            "-Wl,-rpath,@executable_path/../Frameworks", "-o", helper.appendingPathComponent("XcodeMCPPreviewRenderer").path])
        if prebuilt {
            try await previewBinaryOutput(helper.appendingPathComponent("XcodeMCPPreviewRenderer").path, [source.path])
        }
        let agent = try previewAgent(in: root, helper: helper)
        try NativePreviewStaging.prepareApp(product: agent, sourceProduct: source.deletingLastPathComponent(), helper: helper, app: app,
            platform: .macOS)
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: NativePreviewPlatform.macOS.frameworksDirectory(in: app))
        let developerDirectory = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developerDirectory)), artifacts: root)
        let frameworks = app.appendingPathComponent("Contents/Frameworks")
        let stagedLibraries = try NativePreviewStaging.registryLibraries(in: app, previewLibraries: [])
        for binary in runtimeBinaries {
            #expect(try stagedLibraries.contains { try NativePreviewBinary.matches(binary, $0) })
        }
        #expect(try !stagedLibraries.contains { try NativePreviewBinary.matches(unrelated, $0) })
        let paths = try NativePreviewStaging.libraryPaths(in: app, previewLibraries: [],
            registryLibraries: stagedLibraries, sourceOutput: source)
        #expect(paths == ["Contents/Frameworks/Feature.framework/Feature"])
        let dependencyPath = try #require(dependencies.products[dependencyAlias.deletingLastPathComponent().resolvingSymlinksInPath()])
        let stagedDependency = try #require(Bundle(url: frameworks.appendingPathComponent(dependencyPath)))
        let stagedMarker = try #require(stagedDependency.url(forResource: "Marker", withExtension: "txt"))
        #expect(try String(contentsOf: stagedMarker, encoding: .utf8) == "dependency resource")
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies,
            in: NativePreviewPlatform.macOS.frameworksDirectory(in: app), process: process)
        try await previewBinaryOutput(app.appendingPathComponent("Contents/MacOS/XcodeMCPPreviewRenderer").path,
            [frameworks.appendingPathComponent("Feature.framework/Feature").path])
        #expect(try originalBinaries.map { try Data(contentsOf: $0) } == original)
    }

    @Test func standaloneFrameworkTraversesInnerLibrariesWithoutCopyingItsBundleAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let framework = root.appendingPathComponent("Feature.framework")
        let source = framework.appendingPathComponent("Feature")
        let inner = framework.appendingPathComponent("Libraries/libInner.dylib")
        let support = root.appendingPathComponent("Support/libSupport.dylib")
        let resources = framework.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.Feature",
            "CFBundleExecutable": "Feature", "CFBundlePackageType": "FMWK"], format: .binary, options: 0)
            .write(to: resources.appendingPathComponent("Info.plist"))
        try Data("framework resource".utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        try await compilePreviewLibrary(at: support, platform: .macOS, installName: "@loader_path/../../Support/libSupport.dylib")
        try await compilePreviewLibrary(at: inner, platform: .macOS, installName: "@loader_path/Libraries/libInner.dylib", libraries: [support])
        try await compilePreviewLibrary(at: source, platform: .macOS, libraries: [inner])
        for binary in [source, inner, support] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", binary.path])
        }
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", framework.path])
        let original = try [source, inner, support].map { try Data(contentsOf: $0) }
        let target = NativePreviewBuild.Target(moduleName: "Feature", buildableName: "Feature.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", source.path],
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: false)
        let helper = root.appendingPathComponent("Helper")
        let app = root.appendingPathComponent("Preview.app")
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: [target], targets: [target], platform: .macOS,
            in: NativePreviewPlatform.macOS.frameworksDirectory(in: app), sourceProduct: framework)
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loaderSource = root.appendingPathComponent("Loader.c")
        try Data("#include <dlfcn.h>\n#include <stdio.h>\nint main(int argc, char **argv) { if (dlopen(argv[1], RTLD_NOW)) return 0; fputs(dlerror(), stderr); return 1; }\n".utf8)
            .write(to: loaderSource)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-arch", "arm64", loaderSource.path,
            "-Wl,-rpath,@executable_path/../Frameworks",
            "-o", helper.appendingPathComponent("XcodeMCPPreviewRenderer").path])

        try await previewBinaryOutput(helper.appendingPathComponent("XcodeMCPPreviewRenderer").path, [source.path])

        let agent = try previewAgent(in: root, helper: helper)
        try NativePreviewStaging.prepareApp(product: agent, sourceProduct: framework, helper: helper, app: app, platform: .macOS)
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: NativePreviewPlatform.macOS.frameworksDirectory(in: app))

        let developerDirectory = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developerDirectory)), artifacts: root)
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies,
            in: NativePreviewPlatform.macOS.frameworksDirectory(in: app), process: process)

        try await previewBinaryOutput(app.appendingPathComponent("Contents/MacOS/XcodeMCPPreviewRenderer").path,
            [app.appendingPathComponent("Contents/Frameworks/Feature.framework/Feature").path])
        #expect(try [source, inner, support].map { try Data(contentsOf: $0) } == original)
        #expect(try String(contentsOf: app.appendingPathComponent("Contents/Frameworks/Feature.framework/Resources/Marker.txt"),
            encoding: .utf8) == "framework resource")
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--strict", app.appendingPathComponent("Contents/Frameworks/Feature.framework").path])
    }

    @Test(arguments: [false, true])
    func extensionPreviewsUseTheirOwnBundle(linkedLibrary: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("ExtensionView.swift")
        let library = root.appendingPathComponent("ExtensionPreview.o")
        let extensionPath = linkedLibrary ? "Host.app/PlugIns/Extension.appex" : "Extension.appex"
        let target = NativePreviewBuild.Target(moduleName: "Extension", buildableName: "Extension.appex",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["-o", root.appendingPathComponent("\(extensionPath)/Extension.debug.dylib").path]
                + (linkedLibrary ? [library.path] : []),
            linkerWorkingDirectory: nil, objects: linkedLibrary ? [] : [(source.appendingPathExtension("o"), Set([source]))],
            debugDylibEnabled: true, isRunnable: true)
        let targets = [target] + (linkedLibrary ? [NativePreviewBuild.Target(moduleName: "ExtensionPreview",
            buildableName: "ExtensionPreview.o", sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["-o", library.path], linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)] : [])

        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        #expect(selected.host.outputURL == target.outputURL)
        #expect(selected.source.moduleName == (linkedLibrary ? "ExtensionPreview" : "Extension"))
    }

    @Test func sharedAppAndExtensionSourceUsesRunnable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("SharedView.swift")
        let targets = ["Extension.appex", "Host.app"].map { product in
            NativePreviewBuild.Target(moduleName: product, buildableName: product, sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(product)/Preview.debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
                debugDylibEnabled: true, isRunnable: product == "Host.app")
        }
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        #expect(selected.host.outputURL == targets[1].outputURL)
        #expect(selected.source.outputURL == targets[1].outputURL)
    }

    @Test func extensionContainingAppMustEmbedTheSourceBinary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("Extension.appex/Extension.debug.dylib")
        try await compilePreviewLibrary(at: output)
        let wrong = root.appendingPathComponent("Wrong.app/PlugIns/Extension.appex/Extension.debug.dylib")
        let matching = root.appendingPathComponent("Matching.app/PlugIns/Extension.appex/Extension.debug.dylib")
        let unselected = root.appendingPathComponent("Unselected.app/PlugIns/Extension.appex/Extension.debug.dylib")
        try await compilePreviewLibrary(at: wrong, value: 1)
        for embedded in [matching, unselected] {
            try FileManager.default.createDirectory(at: embedded.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: output, to: embedded)
        }
        let hosts = ["Wrong", "Unselected", "Matching"].map { name in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [],
                debugDylibEnabled: true, isRunnable: name != "Unselected")
        }
        #expect(try NativePreviewStaging.containingApp(for: output, targets: hosts)?.path
            == root.appendingPathComponent("Matching.app").path)
        #expect(try NativePreviewStaging.containingApp(for: output, targets: [hosts[0]]) == nil)
    }

    @Test(arguments: [false, true])
    func preparingExtensionPreservesItsResourcesAndSharedFrameworks(nativeClient: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let containing = root.appendingPathComponent("Host.app", isDirectory: true)
        let product = containing.appendingPathComponent("PlugIns/Extension.appex", isDirectory: true)
        let helper = root.appendingPathComponent("Helper", isDirectory: true)
        let app = root.appendingPathComponent("Preview.app", isDirectory: true)
        for directory in [product.appendingPathComponent("Frameworks"), containing.appendingPathComponent("Frameworks"),
                          helper.appendingPathComponent("Frameworks")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let resource = Data("extension resource".utf8)
        let localFramework = Data("extension framework".utf8)
        let sharedFramework = Data("shared framework".utf8)
        try resource.write(to: product.appendingPathComponent("Assets.car"))
        try localFramework.write(to: product.appendingPathComponent("Frameworks/libLocal.dylib"))
        try sharedFramework.write(to: containing.appendingPathComponent("Frameworks/libLocal.dylib"))
        try sharedFramework.write(to: containing.appendingPathComponent("Frameworks/libShared.dylib"))
        try Data("renderer".utf8).write(to: helper.appendingPathComponent("XcodeMCPPreviewRenderer"))
        let info: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap.Host.Extension", "CFBundleExecutable": "Extension",
            "CFBundlePackageType": "XPC!", "MinimumOSVersion": "27.0", "UIDeviceFamily": [1],
            "NSExtension": ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"]]
        let originalInfo = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try originalInfo.write(to: product.appendingPathComponent("Info.plist"))

        let clientIdentifier = nativeClient ? "dev.lynnswap.PreviewClient" : nil
        try NativePreviewStaging.prepareApp(product: product, helper: helper, app: app, containingApp: containing,
            clientIdentifier: clientIdentifier)

        #expect(try Data(contentsOf: app.appendingPathComponent("Assets.car")) == resource)
        #expect(try Data(contentsOf: app.appendingPathComponent("Frameworks/libLocal.dylib")) == localFramework)
        #expect(try Data(contentsOf: app.appendingPathComponent("Frameworks/libShared.dylib")) == sharedFramework)
        let rawInfo = try unsafe PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil)
        let stagedInfo = try #require(rawInfo as? [String: Any])
        #expect(stagedInfo["CFBundleIdentifier"] as? String == (clientIdentifier ?? "dev.lynnswap.Host.Extension"))
        #expect(stagedInfo["CFBundlePackageType"] as? String == "APPL")
        #expect(stagedInfo["UIDeviceFamily"] as? [Int] == [1])
        #expect(stagedInfo["NSExtension"] == nil)
        #expect(try Data(contentsOf: product.appendingPathComponent("Frameworks/libLocal.dylib")) == localFramework)
        #expect(try Data(contentsOf: containing.appendingPathComponent("Frameworks/libLocal.dylib")) == sharedFramework)
        #expect(try Data(contentsOf: product.appendingPathComponent("Info.plist")) == originalInfo)
    }

    @Test(arguments: [true, false])
    func activityNameUsesLocalizedContainingAppWithExtensionFallback(hasContainingApp: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let parent = root.appendingPathComponent("Host.app", isDirectory: true)
        let product = parent.appendingPathComponent("PlugIns/Widget.appex", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (bundle, identifier, info, localized) in [
            (parent, "dev.lynnswap.Host", ["CFBundleName": "Parent fallback", "CFBundleDisplayName": "Parent"],
             ["CFBundleDisplayName": "Parent JA"]),
            (product, "dev.lynnswap.Host.Widget", ["CFBundleName": "Extension"], ["CFBundleName": "Extension JA"]),
        ] {
            let localization = bundle.appendingPathComponent("ja.lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: localization, withIntermediateDirectories: true)
            var propertyList = info
            propertyList["CFBundleIdentifier"] = identifier
            propertyList["CFBundleExecutable"] = "Fixture"
            propertyList["CFBundlePackageType"] = "APPL"
            propertyList["CFBundleDevelopmentRegion"] = "ja"
            try PropertyListSerialization.data(fromPropertyList: propertyList, format: .binary, options: 0)
                .write(to: bundle.appendingPathComponent("Info.plist"))
            try PropertyListSerialization.data(fromPropertyList: localized, format: .xml, options: 0)
                .write(to: localization.appendingPathComponent("InfoPlist.strings"))
        }

        let name = try NativePreviewStaging.appName(product: product, containingApp: hasContainingApp ? parent : nil,
            localization: "ja-JP")
        #expect(name == (hasContainingApp ? "Parent JA" : "Extension JA"))
    }

    @Test func preparingAppReplacesCollidingRendererExecutable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let product = root.appendingPathComponent("Original.app", isDirectory: true)
        let helper = root.appendingPathComponent("Helper", isDirectory: true)
        let app = root.appendingPathComponent("Preview.app", isDirectory: true)
        try FileManager.default.createDirectory(at: product.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalExecutable = Data("original executable".utf8)
        let rendererExecutable = Data("renderer executable".utf8)
        let originalFramework = Data("original framework".utf8)
        let rendererFramework = Data("renderer framework".utf8)
        let resource = Data("source resource".utf8)
        try originalExecutable.write(to: product.appendingPathComponent("XcodeMCPPreviewRenderer"))
        try rendererExecutable.write(to: helper.appendingPathComponent("XcodeMCPPreviewRenderer"))
        try originalFramework.write(to: product.appendingPathComponent("Frameworks/libPreviewRuntime.dylib"))
        try rendererFramework.write(to: helper.appendingPathComponent("Frameworks/libPreviewRuntime.dylib"))
        try resource.write(to: product.appendingPathComponent("Assets.car"))
        let info = ["CFBundleIdentifier": "dev.lynnswap.Original", "CFBundleExecutable": "XcodeMCPPreviewRenderer",
                    "CFBundlePackageType": "APPL", "MinimumOSVersion": "27.0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: product.appendingPathComponent("Info.plist"))

        try NativePreviewStaging.prepareApp(product: product, helper: helper, app: app)

        #expect(try Data(contentsOf: app.appendingPathComponent("XcodeMCPPreviewRenderer")) == rendererExecutable)
        #expect(try Data(contentsOf: app.appendingPathComponent("Frameworks/libPreviewRuntime.dylib")) == rendererFramework)
        #expect(try Data(contentsOf: app.appendingPathComponent("Assets.car")) == resource)
        let rawInfo = try unsafe PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil)
        let stagedInfo = try #require(rawInfo as? [String: Any])
        #expect(stagedInfo["CFBundleIdentifier"] as? String == "dev.lynnswap.Original")
        #expect(stagedInfo["CFBundleExecutable"] as? String == "XcodeMCPPreviewRenderer")
        #expect(try Data(contentsOf: product.appendingPathComponent("XcodeMCPPreviewRenderer")) == originalExecutable)
        #expect(try Data(contentsOf: helper.appendingPathComponent("XcodeMCPPreviewRenderer")) == rendererExecutable)
        #expect(try Data(contentsOf: product.appendingPathComponent("Frameworks/libPreviewRuntime.dylib")) == originalFramework)
    }

    @Test func rendererStartupOverridesQualifiedSettingsAndPreservesResources() throws {
        let originalScene: [String: Any] = ["UIApplicationSupportsMultipleScenes": true,
            "UISceneConfigurations": ["UIWindowSceneSessionRoleApplication": [["UISceneDelegateClassName": "Original.Scene"]]]]
        let input: [String: Any] = [
            "CFBundleIdentifier": "dev.lynnswap.Original",
            "CFBundleExecutable": "Original",
            "CFBundleExecutable-iphonesimulator~ipad": "OriginalTablet",
            "CFBundlePackageType": "FMWK",
            "CFBundlePackageType~ipad": "FMWK",
            "NSPrincipalClass": "Original.Application",
            "NSPrincipalClass-iphonesimulator": "Original.SimulatorApplication",
            "UIMainStoryboardFile": "Main",
            "UIMainStoryboardFile~ipad": "TabletMain",
            "UIApplicationSceneManifest": originalScene,
            "UIApplicationSceneManifest-iphonesimulator~ipad": originalScene,
            "NSExtension~ipad": ["NSExtensionPrincipalClass": "Original.Extension"],
            "MinimumOSVersion": "27.0",
            "CFBundleLocalizations": ["en", "ja"],
            "UIAppFonts": ["FixtureFont.otf"],
            "FixtureCustom": ["environment": "staging"],
        ]
        let output = NativePreviewStaging.rendererInfo(input)

        #expect(output["CFBundleExecutable"] as? String == "XcodeMCPPreviewRenderer")
        #expect(output["CFBundlePackageType"] as? String == "APPL")
        #expect(output["CFBundleExecutable-iphonesimulator~ipad"] == nil)
        #expect(output["CFBundlePackageType~ipad"] == nil)
        #expect(output["NSPrincipalClass"] == nil)
        #expect(output["NSPrincipalClass-iphonesimulator"] == nil)
        #expect(output["UIMainStoryboardFile"] == nil)
        #expect(output["UIMainStoryboardFile~ipad"] == nil)
        #expect(output["UIApplicationSceneManifest-iphonesimulator~ipad"] == nil)
        #expect(output["NSExtension~ipad"] == nil)
        let manifest = try #require(output["UIApplicationSceneManifest"] as? [String: Any])
        let configurations = try #require(manifest["UISceneConfigurations"] as? [String: [[String: String]]])
        #expect(manifest["UIApplicationSupportsMultipleScenes"] as? Bool == false)
        #expect(configurations["UIWindowSceneSessionRoleApplication"]?.first?["UISceneDelegateClassName"]
            == "XcodeMCPPreviewRenderer.PreviewRendererScene")
        #expect(output["MinimumOSVersion"] as? String == "27.0")
        #expect(output["CFBundleIdentifier"] as? String == "dev.lynnswap.Original")
        #expect(output["CFBundleLocalizations"] as? [String] == ["en", "ja"])
        #expect(output["UIAppFonts"] as? [String] == ["FixtureFont.otf"])
        #expect(output["FixtureCustom"] as? [String: String] == ["environment": "staging"])
    }

    @Test func timeoutPreservesCleanupFailure() async {
        let identifier = UUID().uuidString
        do {
            try await NativePreviewTool.withTimeout(seconds: 0) {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch is CancellationError {
                    throw NativeRuntimeError.invocation("failed to delete preview Simulator \(identifier): cleanup failed")
                }
            }
            Issue.record("Expected a rendering timeout")
        } catch {
            let description = String(describing: error)
            #expect(description.contains("Preview rendering exceeded 0 seconds"))
            #expect(description.contains("cleanup failed"))
            #expect(description.contains(identifier))
        }
    }

    @Test func snippetFallbackPreservesTheNativeInterruption() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Xcode.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Frameworks/IDEFoundation.framework"),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = NativePreviewTool(installation: try NativeXcodeInstallation(developerDirectory: app), snippetResultType: 0)
        let input = Data(#"{"workspaceIdentifier":"workspace","sourceFilePath":"File.swift","purpose":"Compute","codeSnippet":"print(42)"}"#.utf8)
        let details = root.appendingPathComponent("RunCodeSnippet-ErrorDetails.txt")
        try Data("PreviewsServices.XPCError.Kind.connectionInterrupted".utf8).write(to: details)
        let native = try JSONSerialization.data(withJSONObject: [
            "type": "completed", "data": ["error": ["summary": "", "detailsPath": details.path]],
        ])
        let context = NativeToolContext(artifactsDirectory: root, artifactsRoot: root, conversationID: "snippet")
        let stream = try await tool.runCodeSnippet(input: input, context: context) {
            AsyncStream { continuation in
                continuation.yield(native)
                continuation.finish()
            }
        }
        var events: [Data] = []
        for await event in stream { events.append(event) }
        let failure = try nativeTestJSON(#require(events.last))
        #expect(try nativeTestField(failure, "type") == .string("error"))
        #expect(try nativeTestField(failure, "data", "error", "detailsPath") == .string(details.path))
        #expect(try nativeTestField(failure, "data", "error", "summary") == .string("""
            This Xcode installation could not resolve the source, destination or build settings for the snippet.
            The connection to Xcode’s preview service was interrupted while running the snippet.
            """))
    }

    @Test(arguments: [1, 2])
    func snippetPreservesNativePlaygroundResults(resultType: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Xcode.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Frameworks/IDEFoundation.framework"),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = NativePreviewTool(installation: try NativeXcodeInstallation(developerDirectory: app), snippetResultType: resultType)
        let input = Data(#"{"workspaceIdentifier":"workspace","sourceFilePath":"File.swift","purpose":"Compute","codeSnippet":"1 + 2"}"#.utf8)
        let native = Data(#"{"type":"completed","data":{"executionResults":"3"}}"#.utf8)
        let context = NativeToolContext(artifactsDirectory: root, artifactsRoot: root, conversationID: "snippet")
        let stream = try await tool.runCodeSnippet(input: input, context: context) {
            AsyncStream { continuation in
                continuation.yield(native)
                continuation.finish()
            }
        }
        var events: [Data] = []
        for await event in stream { events.append(event) }
        #expect(events == [native])
    }

    @Test func unavailableInputContractPreservesNativeEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Xcode.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Frameworks/IDEFoundation.framework"),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = NativePreviewTool(installation: try NativeXcodeInstallation(developerDirectory: app))
        let input = try JSONEncoder().encode(PreviewInput(temporaryArtifactsPath: root.path, sourceFilePath: "ContentView.swift"))
        let nativeEvent = Data(#"{"type":"completed","data":{"native":true}}"#.utf8)
        let stream = try await tool.execute(inputType: PreviewInput.self, input: input, artifactsRoot: root) {
            AsyncStream { continuation in
                continuation.yield(nativeEvent)
                continuation.finish()
            }
        }
        var events: [Data] = []
        for await event in stream { events.append(event) }
        #expect(events == [nativeEvent])
    }

    private func previewAgent(in root: URL, helper: URL, platform: NativePreviewPlatform = .macOS) throws -> URL {
        let agent = root.appendingPathComponent("PreviewAgent.app")
        try FileManager.default.createDirectory(at: platform.resourcesDirectory(in: agent), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: platform.executableDirectory(in: agent), withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap.PreviewAgent", "CFBundleName": "PreviewAgent",
            "CFBundleExecutable": "Original", "CFBundlePackageType": "APPL"]
        if platform == .iOS { info["UIDeviceFamily"] = [1, 2] }
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: platform.infoURL(in: agent))
        try FileManager.default.copyItem(at: helper.appendingPathComponent("XcodeMCPPreviewRenderer"),
            to: platform.executableDirectory(in: agent).appendingPathComponent("Original"))
        return agent
    }
}

private struct PreviewInput: Codable {
    let temporaryArtifactsPath: String
    let sourceFilePath: String
}
