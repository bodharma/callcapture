import Foundation
import GRDB
import Security
import Testing
@testable import CallCapture

@Suite("Settings credential isolation")
struct CredentialStoreTests {
    @Test("legacy interaction-required results expose unlock instead of losing saved status")
    func legacyInteractionRequiredStaysLocked() {
        #expect(KeychainHelper.requiresUnlock(errSecInteractionRequired))
        #expect(KeychainHelper.requiresUnlock(errSecInteractionNotAllowed))
        #expect(!KeychainHelper.requiresUnlock(errSecItemNotFound))
    }

    @Test("cancelling unlock stops the remaining prompts and restores normal setters")
    func cancelStopsUnlockBatch() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase(path: directory.appendingPathComponent("settings.db").path)
        let store = InMemoryCredentialStore(syntheticSecrets)
        store.deniesReads = true; store.cancelUnlockAccount = "remote_api_key"
        let settings = SettingsManager(database: database, credentialStore: store)
        #expect(throws: CancellationError.self) { try settings.unlockCredentials() }
        #expect(store.unlocks == 1 && store.writes.isEmpty)
        #expect(store.values == syntheticSecrets)
        settings.remoteApiKey = "synthetic-edited-key"
        #expect(store.writes.count == 1)
    }
    @Test("interactive unlock cannot block controls during owned work")
    func unlockRequiresIdleControls() {
        #expect(CredentialUnlockPolicy.problem(activity: .init(), assistantActive: false) == nil)
        #expect(CredentialUnlockPolicy.problem(activity: .init(state: .recording), assistantActive: false) != nil)
        #expect(CredentialUnlockPolicy.problem(activity: .init(state: .transcribing), assistantActive: false) != nil)
        #expect(CredentialUnlockPolicy.problem(activity: .init(playbackBlocked: true), assistantActive: false) != nil)
        #expect(CredentialUnlockPolicy.problem(activity: .init(), assistantActive: true) != nil)
    }
    @Test("silent Keychain reads restore the previous process interaction policy")
    func interactionPolicyIsRestored() {
        var states: [Bool] = []
        let result = KeychainHelper.withInteractionPolicy(allow: false,
            get: { $0.pointee = true; return errSecSuccess },
            set: { states.append($0); return errSecSuccess },
            operation: { 42 })
        #expect(result == 42)
        #expect(states == [false, true])
        var read = false
        let denied: Int? = KeychainHelper.withInteractionPolicy(allow: false,
            get: { $0.pointee = true; return errSecSuccess },
            set: { _ in errSecAuthFailed }, operation: { read = true; return 1 })
        #expect(denied == nil && !read)
        var restoreCalls = 0
        let unrestored: Int? = KeychainHelper.withInteractionPolicy(allow: false,
            get: { $0.pointee = true; return errSecSuccess },
            set: { _ in restoreCalls += 1; return restoreCalls == 1 ? errSecSuccess : errSecAuthFailed },
            operation: { 42 })
        #expect(unrestored == nil && restoreCalls == 2)
    }

    @Test("locked credentials remain saved and unlock only through the explicit action")
    func explicitUnlockDoesNotRewriteSecrets() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase(path: directory.appendingPathComponent("settings.db").path)
        let store = InMemoryCredentialStore(syntheticSecrets)
        store.deniesReads = true
        let settings = SettingsManager(database: database, credentialStore: store)
        #expect(settings.credentialsLocked)
        #expect(settings.hasSecret(.openrouter))
        #expect(store.unlocks == 0 && store.writes.isEmpty)
        try settings.unlockCredentials()
        #expect(!settings.credentialsLocked)
        #expect(settings.openRouterApiKey == syntheticSecrets["openrouter_api_key"])
        #expect(store.unlocks == 5 && store.writes.isEmpty)
        #expect(store.values == syntheticSecrets)
        #expect(try database.dbPool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM settings") } == 0)
    }

    private var syntheticSecrets: [String: String] {
        ["remote_api_key": "synthetic-remote-secret", "assemblyai_api_key": "synthetic-assembly-secret",
         "deepgram_api_key": "synthetic-deepgram-secret", "llm_api_key": "synthetic-llm-secret",
         "openrouter_api_key": "synthetic-router-secret"]
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("bootstrap only reads credentials and never rewrites settings")
    func bootstrapDoesNotSave() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase(path: directory.appendingPathComponent("settings.db").path)
        let store = InMemoryCredentialStore(syntheticSecrets)
        let settings = SettingsManager(database: database, credentialStore: store)
        #expect(settings.remoteApiKey == syntheticSecrets["remote_api_key"])
        #expect(settings.assemblyAIApiKey == syntheticSecrets["assemblyai_api_key"])
        #expect(settings.deepgramApiKey == syntheticSecrets["deepgram_api_key"])
        #expect(settings.llmApiKey == syntheticSecrets["llm_api_key"])
        #expect(settings.openRouterApiKey == syntheticSecrets["openrouter_api_key"])
        #expect(Set(store.reads) == Set(syntheticSecrets.keys))
        #expect(store.writes.isEmpty)
        #expect(store.values == syntheticSecrets)
        #expect(try database.dbPool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM settings") } == 0)
    }

    @Test("denied credential reads never delete existing secrets during bootstrap")
    func deniedReadsDoNotClear() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase(path: directory.appendingPathComponent("settings.db").path)
        let store = InMemoryCredentialStore(syntheticSecrets)
        store.deniesReads = true
        let settings = SettingsManager(database: database, credentialStore: store)
        #expect(settings.remoteApiKey.isEmpty)
        #expect(settings.openRouterApiKey.isEmpty)
        #expect(store.writes.isEmpty)
        #expect(store.values == syntheticSecrets)
    }

    @Test("explicit edits and clears write only credential markers to SQLite")
    func explicitChangesPersistSafely() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase(path: directory.appendingPathComponent("settings.db").path)
        let store = InMemoryCredentialStore(syntheticSecrets)
        let settings = SettingsManager(database: database, credentialStore: store)
        settings.remoteApiKey = "replacement-remote-secret"
        settings.assemblyAIApiKey = "replacement-assembly-secret"
        settings.deepgramApiKey = "replacement-deepgram-secret"
        settings.llmApiKey = "replacement-llm-secret"
        settings.openRouterApiKey = ""
        #expect(store.writes.count == 5)
        #expect(store.values["remote_api_key"] == "replacement-remote-secret")
        #expect(store.values["openrouter_api_key"] == nil)
        let values = try database.dbPool.read { try String.fetchAll($0, sql: "SELECT value FROM settings") }
        #expect(values.count == 5)
        #expect(Set(values) == ["keychain"])
        let reloaded = SettingsManager(database: database, credentialStore: store)
        #expect(reloaded.remoteApiKey == "replacement-remote-secret")
        #expect(reloaded.openRouterApiKey.isEmpty)
        #expect(store.writes.count == 5)
    }

    @MainActor @Test("runtime credentials never enter requests, saved maps, or exported notes")
    func credentialsStayOutOfArtifacts() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase(path: directory.appendingPathComponent("settings.db").path)
        let store = InMemoryCredentialStore(syntheticSecrets)
        let settings = SettingsManager(database: database, credentialStore: store)
        let map = LiveMeetingModel()
        try map.begin(sessionID: "synthetic", title: "Synthetic meeting",
                      audioPath: directory.appendingPathComponent("meeting.wav").path,
                      speechLanguage: "en", notesLanguage: "en",
                      configuration: .init(enabled: false, baseURL: URL(string: "https://example.invalid/v1")!,
                                           apiKey: settings.openRouterApiKey, model: "synthetic"))
        map.addManualNote("Synthetic note", kind: .note)
        map.end()
        let exported = try map.exportMarkdown(to: directory)
        let persisted = directory.appendingPathComponent("meeting_live.json")
        let session = Session(id: "synthetic", title: "Synthetic", sourceApp: "test", startedAt: Date(),
                              audioPath: directory.appendingPathComponent("meeting.wav").path, status: "recording")
        let request = try JSONEncoder().encode(JobRequest.transcribe(session: session, settings: settings))
        let contents = [String(decoding: request, as: UTF8.self), try String(contentsOf: exported, encoding: .utf8),
                        try String(contentsOf: persisted, encoding: .utf8)]
        for secret in syntheticSecrets.values {
            #expect(contents.allSatisfy { !$0.contains(secret) })
        }
        #expect(store.writes.isEmpty)
    }
}
