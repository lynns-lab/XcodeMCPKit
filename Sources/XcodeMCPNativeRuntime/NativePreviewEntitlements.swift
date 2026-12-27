import Foundation
import MachOKit
import Security

@safe
@MainActor
struct NativePreviewEntitlements {
    let signed: Data?
    let simulatorSections: [String: Data]

    var simulator: Data? { simulatorSections["__entitlements"] }

    static func read(from bundle: URL) throws -> Self {
        guard let executable = Bundle(url: bundle)?.executableURL else {
            throw NativeRuntimeError.unsupportedContract("The preview product has no main executable: \(bundle.path)")
        }
        guard let file = try NativePreviewBinary.file(at: executable) else {
            throw NativeRuntimeError.unsupportedContract("The preview product has no arm64 executable: \(executable.path)")
        }
        return try Self(signed: signedEntitlements(in: bundle), simulatorSections: readSimulatorSections(in: executable, file: file))
    }

    private static func staticCode(at bundle: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        let createStatus = unsafe SecStaticCodeCreateWithPath(bundle as CFURL, [], &code)
        try check(createStatus, operation: "SecStaticCodeCreateWithPath", bundle: bundle)
        guard let code else {
            throw NativeRuntimeError.unsupportedContract("Security returned no code object for \(bundle.path)")
        }
        return code
    }

    static func needsSigning(_ file: URL, infoPlistChanged: Bool) throws -> Bool {
        // The linker can sign the arm64 slice while leaving Intel code unsigned.
        let flags = SecCSFlags(rawValue: kSecCSBasicValidateOnly | kSecCSCheckAllArchitectures)
        let status = try SecStaticCodeCheckValidity(staticCode(at: file), flags, nil)
        return status == errSecCSUnsigned || (infoPlistChanged && status == errSecCSInfoPlistFailed)
    }

    static func executableEntitlements(for output: URL?, architecture: String, platform: NativePreviewPlatform) throws -> Self? {
        guard let output else { return nil }
        // A Debug build can link the app's code into a dylib. The launcher
        // carries the process entitlements in that case.
        let bundle = NativePreviewStaging.productBundle(containing: output)
        let executable = bundle.flatMap { Bundle(url: $0)?.executableURL } ?? output
        guard let file = try NativePreviewBinary.file(at: executable, architecture: architecture),
              file.header.fileType == .execute else { return nil }
        if platform.isSimulator {
            return try Self(signed: nil, simulatorSections: readSimulatorSections(in: executable, file: file))
        }
        return try Self(signed: signedEntitlements(in: bundle ?? executable), simulatorSections: [:])
    }

    private static func signedEntitlements(in bundle: URL) throws -> Data? {
        let code = try staticCode(at: bundle)
        var information: CFDictionary?
        let informationStatus = unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        try check(informationStatus, operation: "SecCodeCopySigningInformation", bundle: bundle)
        guard let information = information as? [String: Any] else {
            throw NativeRuntimeError.unsupportedContract("Security returned no signing information for \(bundle.path)")
        }
        guard let value = information[kSecCodeInfoEntitlementsDict as String] else {
            // CopySigningInformation also succeeds for unsigned products.
            guard information[kSecCodeInfoEntitlements as String] == nil else {
                throw NativeRuntimeError.unsupportedContract("The preview product has entitlements in an unsupported format: \(bundle.path)")
            }
            return nil
        }
        guard let entitlements = value as? [String: Any] else {
            throw NativeRuntimeError.unsupportedContract("The preview product's signed entitlements are not a dictionary: \(bundle.path)")
        }
        return try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
    }

    private static func readSimulatorSections(in executable: URL, file: MachOFile) throws -> [String: Data] {
        // Both encodings describe Simulator capabilities separately from the code signature.
        try NativePreviewBinary.sections(in: file, at: executable, segment: "__TEXT", names: ["__entitlements", "__ents_der"])
    }

    private static func check(_ status: OSStatus, operation: String, bundle: URL) throws {
        guard status == errSecSuccess else {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Security error"
            throw NativeRuntimeError.invocation("\(operation) failed for \(bundle.path) (\(status)): \(message)")
        }
    }
}
