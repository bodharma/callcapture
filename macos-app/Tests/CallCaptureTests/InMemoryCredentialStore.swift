@testable import CallCapture

/// Test-owned credentials; never reads the user's Keychain.
final class InMemoryCredentialStore: CredentialStore {
    var values: [String: String]
    var deniesReads = false
    private var unlocked: Set<String> = []
    var lockedAccounts: Set<String> { deniesReads ? Set(values.keys).subtracting(unlocked) : [] }
    private(set) var unlocks = 0
    var cancelUnlockAccount: String?
    private(set) var reads: [String] = []
    private(set) var writes: [(account: String, value: String)] = []

    init(_ values: [String: String] = [:]) { self.values = values }

    func load(for account: String) -> String {
        reads.append(account)
        return deniesReads && !unlocked.contains(account) ? "" : values[account, default: ""]
    }

    func save(_ value: String, for account: String) {
        writes.append((account, value))
        values[account] = value.isEmpty ? nil : value
    }

    func unlock(for account: String) throws -> String {
        unlocks += 1
        if account == cancelUnlockAccount { throw CancellationError() }
        unlocked.insert(account)
        return values[account, default: ""]
    }
}
