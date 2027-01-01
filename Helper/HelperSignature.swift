import Foundation
import Security

/// Whether the daemon binary now on disk is one this daemon may make way for.
///
/// launchd will run whatever is at that path as root, and it will do so at the
/// next reboot whatever is decided here. What this prevents is the daemon
/// *bringing that forward* for a binary that is damaged, half copied, or not
/// Keepy Uppy's: the one already running keeps its place instead.
enum HelperSignature {
    /// `nil` if the binary satisfies the requirement clients already hold the
    /// daemon to, otherwise why not.
    static func problem(inBundleAt bundlePath: String) -> String? {
        // An ad-hoc build has no team to check for, the same as on every
        // connection — see `SigningRequirement.isEnforced`.
        guard SigningRequirement.isEnforced else { return nil }

        let url = URL(fileURLWithPath: bundlePath).appendingPathComponent("Contents/MacOS/KeepyUppyHelper")
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else { return describe(status) }

        var requirement: SecRequirement?
        status = SecRequirementCreateWithString(
            SigningRequirement.helperRequirement as CFString, [], &requirement)
        guard status == errSecSuccess, let requirement else { return describe(status) }

        // Every architecture, because launchd and not this process chooses which
        // one runs.
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        status = SecStaticCodeCheckValidity(code, flags, requirement)
        return status == errSecSuccess ? nil : describe(status)
    }

    private static func describe(_ status: OSStatus) -> String {
        let text = SecCopyErrorMessageString(status, nil) as String? ?? "unknown error"
        return "\(text) (\(status))"
    }
}
