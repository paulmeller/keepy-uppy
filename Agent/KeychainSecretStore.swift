import Foundation
import Security

/// The live credential store: this user's login Keychain.
///
/// Compiled into the app, the agent and the CLI by `project.yml`, and not in
/// `Shared/`, because the root helper has no business reading anybody's tokens.
///
/// **Refuses to touch the Keychain inside XCTest.** The suite runs inside the
/// app, so this would otherwise be the developer's own. Not `#if DEBUG`, for the
/// reason `UserNotificationService` gives.
struct KeychainSecretStore {
    enum Failure: Error, Equatable {
        case refusedUnderTest
        case keychain(OSStatus)

        var message: String {
            switch self {
            case .refusedUnderTest: return "The Keychain isn't used by tests."
            case .keychain(let status):
                let why = SecCopyErrorMessageString(status, nil) as String?
                return "The Keychain refused: \(why ?? "error \(status)")"
            }
        }
    }

    private static let service = PreferencesSuite.productionName

    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: account]
    }

    /// Nil when there is nothing stored.
    ///
    /// May block for as long as macOS shows a dialog, so the agent never calls
    /// it on its main thread.
    func read(_ account: String) throws -> Data? {
        guard !PreferencesSuite.isRunningTests else { throw Failure.refusedUnderTest }
        var query = query(account)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
        return result as? Data
    }

    /// Nil removes it.
    func write(_ data: Data?, _ account: String) throws {
        guard !PreferencesSuite.isRunningTests else { throw Failure.refusedUnderTest }
        guard let data else {
            let status = SecItemDelete(query(account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
            return
        }
        var status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(account)
            item[kSecValueData] = data
            item[kSecAttrLabel] = "Keepy Uppy"
            if let access = Self.access() { item[kSecAttrAccess] = access }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }

    /// Lets the agent and the CLI read what the app saves without macOS asking
    /// the user each time. By default only the program that made an item may.
    ///
    /// Deprecated, and there is nothing else: the replacement is a shared access
    /// group, which needs an entitlement and a provisioning profile that a
    /// Developer ID command-line tool cannot carry.
    private static func access() -> SecAccess? {
        guard let directory = Bundle.main.executableURL?.deletingLastPathComponent() else { return nil }
        let programs = ["Keepy Uppy", "KeepyUppyAgent", "keepy-uppy"].compactMap { name -> SecTrustedApplication? in
            var program: SecTrustedApplication?
            SecTrustedApplicationCreateFromPath(directory.appendingPathComponent(name).path, &program)
            return program
        }
        var access: SecAccess?
        SecAccessCreate("Keepy Uppy" as CFString, programs as CFArray, &access)
        return access
    }
}

extension KeychainSecretStore: AlertSecretStoring {
    private func account(_ provider: AlertProvider) -> String { "alerts.\(provider.rawValue)" }

    func secret(for provider: AlertProvider) throws -> AlertSecret? {
        try read(account(provider)).flatMap { try? JSONDecoder().decode(AlertSecret.self, from: $0) }
    }

    func save(_ secret: AlertSecret, for provider: AlertProvider) throws {
        try write(secret.isEmpty ? nil : JSONEncoder().encode(secret), account(provider))
    }
}

extension KeychainSecretStore: RemoteCockpitTokenStoring {
    private static let cockpitAccount = "remote-cockpit.token"

    func cockpitToken() throws -> String? {
        try read(Self.cockpitAccount).flatMap { String(data: $0, encoding: .utf8) }
    }

    func saveCockpitToken(_ token: String) throws {
        try write(Data(token.utf8), Self.cockpitAccount)
    }
}
