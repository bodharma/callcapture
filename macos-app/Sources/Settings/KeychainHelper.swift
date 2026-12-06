import Foundation
import OSLog
import Security
import LocalAuthentication

protocol CredentialStore {
    func save(_ value: String, for account: String)
    func load(for account: String) -> String
    func unlock(for account: String) throws -> String
    var lockedAccounts: Set<String> { get }
}

extension CredentialStore {
    func unlock(for account: String) -> String { load(for: account) }
    var lockedAccounts: Set<String> { [] }
}

struct KeychainCredentialStore: CredentialStore {
    func save(_ value: String, for account: String) { KeychainHelper.save(value, for: account) }
    func load(for account: String) -> String { KeychainHelper.load(for: account) }
    func unlock(for account: String) throws -> String { try KeychainHelper.unlock(for: account) }
    var lockedAccounts: Set<String> { KeychainHelper.lockedAccounts }
}

/// Minimal Keychain wrapper for storing and retrieving API key strings.
///
/// Each key is stored as a generic password under the app's service name,
/// identified by an account string that matches the settings key.
enum KeychainHelper {
    private static let lock = NSLock()
    private static var cache: [String: String] = [:]
    private static var locked: Set<String> = []
    static var lockedAccounts: Set<String> { lock.withLock { locked } }

    private static let service = "com.callcapture.app"
    private static let logger = Logger(
        subsystem: "com.callcapture.app",
        category: "Keychain"
    )

    /// Saves a string value to the Keychain for the given account.
    ///
    /// - Parameters:
    ///   - value: The secret string to store.
    ///   - account: The account identifier (e.g. "remote_api_key").
    static func save(_ value: String, for account: String) {
        lock.lock(); defer { lock.unlock() }
        cache[account] = nil
        guard let data = value.data(using: .utf8) else { return }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        // Remove any existing item first.
        SecItemDelete(query as CFDictionary)

        guard !value.isEmpty else { locked.remove(account); return }

        var addQuery = query
        addQuery[kSecValueData as String] = data

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status != errSecSuccess {
            logger.error("Keychain save failed for \(account): \(status)")
        } else {
            cache[account] = value
            locked.remove(account)
        }
    }

    /// Retrieves a string value from the Keychain for the given account.
    ///
    /// - Parameter account: The account identifier.
    /// - Returns: The stored string, or an empty string if not found.
    static func load(for account: String) -> String { (try? read(for: account, allowInteraction: false)) ?? "" }

    static func unlock(for account: String) throws -> String { try read(for: account, allowInteraction: true) }

    static func requiresUnlock(_ status: OSStatus) -> Bool {
        [errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed, errSecUserCanceled].contains(status)
    }

    private static func read(for account: String, allowInteraction: Bool) throws -> String {
        lock.lock(); defer { lock.unlock() }
        if let value = cache[account] { return value }
        let context = LAContext()
        context.interactionNotAllowed = !allowInteraction
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]

        var result: AnyObject?
        let status = withInteractionPolicy(allow: allowInteraction) {
            SecItemCopyMatching(query as CFDictionary, &result)
        } ?? errSecInteractionNotAllowed

        guard status == errSecSuccess,
              let data = result as? Data,
              let string = String(data: data, encoding: .utf8) else {
            if requiresUnlock(status) {
                locked.insert(account)
                if allowInteraction { throw CancellationError() }
            } else if status == errSecItemNotFound {
                locked.remove(account)
            } else {
                logger.error("Keychain load failed for \(account): \(status)")
            }
            return ""
        }
        cache[account] = string
        locked.remove(account)
        return string
    }

    // Legacy file-based items ignore LAContext; serialize and restore this process's UI policy.
    static func withInteractionPolicy<T>(allow: Bool,
        get: (UnsafeMutablePointer<DarwinBoolean>) -> OSStatus = SecKeychainGetUserInteractionAllowed,
        set: (Bool) -> OSStatus = SecKeychainSetUserInteractionAllowed,
        operation: () -> T
    ) -> T? {
        var previous: DarwinBoolean = false
        guard get(&previous) == errSecSuccess, set(allow) == errSecSuccess else { return nil }
        let result = operation()
        guard set(previous.boolValue) == errSecSuccess else {
            logger.error("Failed to restore this process's Keychain interaction policy")
            return nil
        }
        return result
    }
}
