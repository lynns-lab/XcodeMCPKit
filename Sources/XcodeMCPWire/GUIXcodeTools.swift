/// Tools whose context and results belong to the running GUI Xcode.
package enum GUIXcodeTools {
    package static let supplementalNames: Set<String> = ["XcodeListWindows", "GetTopCrashIssues", "GetCrashIssueLogs"]
    // Xcode lists XcodeMessageSend among enabled headless actions when available,
    // but its input requires an actual workspace tab.
    package static let names = supplementalNames.union(["XcodeMessageSend"])
}
