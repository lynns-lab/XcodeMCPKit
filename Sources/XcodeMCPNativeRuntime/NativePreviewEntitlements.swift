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
        return try Self(signed: signedEntitlements(in: bundle),
                        simulatorSections: readSimulatorSections(in: executable))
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

    static func isUnsigned(_ file: URL) throws -> Bool {
        // The linker can sign the arm64 slice while leaving Intel code unsigned.
        let flags = SecCSFlags(rawValue: kSecCSBasicValidateOnly | kSecCSCheckAllArchitectures)
        return try SecStaticCodeCheckValidity(staticCode(at: file), flags, nil) == errSecCSUnsigned
    }

    static func executableEntitlements(for output: URL?, architecture: String, platform: NativePreviewPlatform) throws -> Self? {
        guard let output else { return nil }
        // A Debug build can link the app's code into a dylib. The launcher
        // carries the process entitlements in that case.
        let bundle = NativePreviewStaging.productBundle(containing: output)
        let executable = bundle.flatMap { Bundle(url: $0)?.executableURL } ?? output
        guard try NativePreviewBinary.file(at: executable, architecture: architecture)?.header.fileType == .execute else { return nil }
        if platform.isSimulator {
            return try Self(signed: nil, simulatorSections: readSimulatorSections(in: executable, architecture: architecture))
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

    private static func readSimulatorSections(in executable: URL, architecture: String = "arm64") throws -> [String: Data] {
        guard let file = try NativePreviewBinary.file(at: executable, architecture: architecture) else {
            throw NativeRuntimeError.unsupportedContract("The preview product has no \(architecture) executable: \(executable.path)")
        }
        // Both encodings describe Simulator capabilities separately from the code signature.
        let sections = file.sections64.filter {
            $0.segmentName == "__TEXT" && ($0.sectionName == "__entitlements" || $0.sectionName == "__ents_der")
        }
        guard !sections.isEmpty else { return [:] }
        let data = try Data(contentsOf: executable, options: .mappedIfSafe)
        var result: [String: Data] = [:]
        for section in sections {
            let (start, overflowed) = file.headerStartOffset.addingReportingOverflow(section.offset)
            guard !overflowed, start >= 0, section.size >= 0, start <= data.count, section.size <= data.count - start else {
                throw NativeRuntimeError.unsupportedContract("The preview product's Simulator entitlement section is truncated: \(executable.path)")
            }
            result[section.sectionName] = data.subdata(in: start..<(start + section.size))
        }
        return result
    }

    private static func check(_ status: OSStatus, operation: String, bundle: URL) throws {
        guard status == errSecSuccess else {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Security error"
            throw NativeRuntimeError.invocation("\(operation) failed for \(bundle.path) (\(status)): \(message)")
        }
    }
}
