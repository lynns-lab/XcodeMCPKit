import Foundation
import Testing
@testable import XcodeMCPNativeRuntime

@Suite
@MainActor
struct NativePreviewEntitlementsTests {
    @Test(arguments: [false, true])
    func signedAndSimulatorEntitlementsRemainDistinct(universal: Bool) async throws {
        let simulator = try plist(["application-identifier": "FIXTURE.dev.lynnswap.Preview",
                                   "com.apple.security.application-groups": ["group.dev.lynnswap.Preview"]])
        let signed = ["keychain-access-groups": ["FIXTURE.dev.lynnswap.SharedKeychain"]]
        let product = try await Product(simulator: simulator, universal: universal)
        defer { try? FileManager.default.removeItem(at: product.root) }
        let signedURL = product.root.appendingPathComponent("signed.plist")
        try plist(signed).write(to: signedURL)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", "--entitlements", signedURL.path, product.bundle.path])

        let entitlements = try NativePreviewEntitlements.read(from: product.bundle)
        #expect(entitlements.simulator == simulator)
        let signedData = try #require(entitlements.signed)
        let dictionary = try PropertyListDecoder().decode([String: [String]].self, from: signedData)
        #expect(dictionary == signed)
    }

    @Test func unsignedProductWithoutEntitlementsIsAllowed() async throws {
        let product = try await Product(simulator: nil)
        defer { try? FileManager.default.removeItem(at: product.root) }
        let entitlements = try NativePreviewEntitlements.read(from: product.bundle)
        #expect(entitlements.signed == nil)
        #expect(entitlements.simulator == nil)
    }

    @Test(arguments: [NativePreviewPlatform.iOS, .macOS], [false, true])
    func snippetPreservesHostCapabilities(platform: NativePreviewPlatform, plugin: Bool) async throws {
        let simulator = platform.isSimulator ? try plist(["application-identifier": "FIXTURE.dev.lynnswap.Preview"]) : nil
        let product = try await Product(simulator: simulator, platform: platform)
        defer { try? FileManager.default.removeItem(at: product.root) }
        if !platform.isSimulator {
            let signed = product.root.appendingPathComponent("signed.plist")
            try plist(["com.apple.security.app-sandbox": true, "com.apple.security.network.client": true]).write(to: signed)
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", "--entitlements", signed.path, product.bundle.path])
        }
        let entitlements = try NativePreviewEntitlements.read(from: product.bundle)
        #expect((entitlements.signed == nil) == platform.isSimulator)
        #expect(entitlements.simulator == simulator)

        let source = product.root.appendingPathComponent("Value.swift")
        try Data("let value = 42".utf8).write(to: source)
        let object = product.root.appendingPathComponent("Value.o")
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", platform.sdk, "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let frontend = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "swift-frontend"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let executable = platform.executableDirectory(in: product.bundle).appendingPathComponent("Original")
        var link = ["clang", object.path, "-o", executable.path]
        if plugin {
            let bundle = product.root.appendingPathComponent("Plugin.bundle")
            let directory = platform.executableDirectory(in: bundle)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let binary = directory.appendingPathComponent("Plugin")
            try plist(["CFBundleExecutable": "Plugin", "CFBundlePackageType": "BNDL"]).write(to: platform.infoURL(in: bundle))
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", platform.sdk, "clang", "-target", platform.triple,
                "-isysroot", sdk, "-bundle", product.root.appendingPathComponent("main.c").path, "-o", binary.path])
            link = ["clang", "-bundle", "-bundle_loader", executable.path, object.path, "-o", binary.path]
        } else if platform.isSimulator {
            let intermediate = product.root.appendingPathComponent("simulator.plist")
            link.append("-Wl,-sectcreate,__TEXT,__entitlements," + intermediate.path)
            try FileManager.default.removeItem(at: intermediate)
        }
        let target = NativePreviewBuild.Target(moduleName: "Fixture", buildableName: plugin ? "Plugin.bundle" : "Fixture.app", sdkRoot: platform.sdk,
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: link,
            linkerWorkingDirectory: product.root.path, objects: [(object, [source])], debugDylibEnabled: false, isRunnable: true,
            compilerCommand: .init(arguments: [frontend, "-frontend", "-c", "-parse-as-library", "-module-name", "Fixture",
                "-primary-file", source.path, "-sdk", sdk, "-target", platform.triple, "-o", object.path], workingDirectory: product.root))
        let snippet = NativeCodeSnippet(workspaceIdentifier: "fixture", sourceFilePath: source.lastPathComponent,
            codeSnippet: "print(value)", purpose: "Check host capabilities", timeout: nil)
        let developer = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let installation = try NativeXcodeInstallation(developerDirectory: URL(filePath: developer))
        try await NativePreviewTool.withStagedDirectory(in: product.root) { directory in
            let program = try await snippet.build(source: source, selection: .init(source: target, host: target), platform: platform,
                directory: directory, session: NativePreviewSession(directory: directory, artifactsRoot: product.root),
                process: NativePreviewProcess(installation: installation, artifacts: directory))
            let app = try #require(NativePreviewStaging.productBundle(containing: program.executable))
            let copy = try NativePreviewEntitlements.read(from: app)
            #expect(copy.simulator == simulator)
            #expect(copy.signed == entitlements.signed)
        }
    }

    private func plist(_ value: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }
}

@MainActor
private struct Product {
    let root: URL
    let bundle: URL

    init(simulator: Data?, universal: Bool = false, platform: NativePreviewPlatform = .iOS) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("preview-entitlements-\(UUID().uuidString)", isDirectory: true)
        bundle = root.appendingPathComponent("Fixture.app", isDirectory: true)
        let binaries = platform.executableDirectory(in: bundle)
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        do {
            let info = ["CFBundleIdentifier": "dev.lynnswap.PreviewEntitlementsFixture",
                        "CFBundleExecutable": "Original", "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: platform.infoURL(in: bundle))
            let source = root.appendingPathComponent("main.c")
            try Data("int main(void) { return 0; }\n".utf8).write(to: source)
            let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", platform.sdk, "--show-sdk-path"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let executable = binaries.appendingPathComponent("Original")
            let arm64 = universal ? root.appendingPathComponent("arm64") : executable
            let baseArguments = ["--sdk", platform.sdk, "clang", "-isysroot", sdk, source.path,
                                 "-Wl,-no_adhoc_codesign"]
            var arguments = baseArguments + ["-target", platform.triple, "-o", arm64.path]
            if let simulator {
                let entitlements = root.appendingPathComponent("simulator.plist")
                try simulator.write(to: entitlements)
                arguments += ["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__entitlements", "-Xlinker", entitlements.path]
            }
            try await previewBinaryOutput("/usr/bin/xcrun", arguments)
            if universal {
                let x86_64 = root.appendingPathComponent("x86_64")
                try await previewBinaryOutput("/usr/bin/xcrun", baseArguments + ["-target", "x86_64-apple-ios18.4-simulator", "-o", x86_64.path])
                try await previewBinaryOutput("/usr/bin/xcrun", ["lipo", "-create", x86_64.path, arm64.path, "-output", executable.path])
            }
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }
}
