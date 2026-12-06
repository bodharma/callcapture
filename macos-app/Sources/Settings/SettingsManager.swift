import Foundation
import GRDB
import OSLog
import Observation

/// Manages application settings backed by the GRDB `settings` table
/// and Keychain for sensitive values (API keys).
///
/// Every property change is persisted immediately. API keys are stored
/// in the Keychain; only a reference marker is kept in SQLite.
@Observable
final class SettingsManager {

    var defaultEngine: TranscriptionEngine = .localWhisper { didSet { persist("default_engine", defaultEngine.rawValue) } }
    var whisperModel: WhisperModel = .base { didSet { persist("whisper_model", whisperModel.rawValue) } }
    var remoteProvider: RemoteProvider = .groq { didSet { persist("remote_provider", remoteProvider.rawValue) } }

    /// Legacy single-key field, used by Groq/OpenAI Whisper.
    var remoteApiKey: String = "" {
        didSet { persistCredential(remoteApiKey, for: "remote_api_key") }
    }

    /// AssemblyAI key — split from `remoteApiKey` so the user can hold both
    /// AssemblyAI + Deepgram credentials at once and the `.auto` provider can
    /// pick between them at transcribe time based on `session.language`.
    var assemblyAIApiKey: String = "" {
        didSet { persistCredential(assemblyAIApiKey, for: "assemblyai_api_key") }
    }

    /// Deepgram key (see `assemblyAIApiKey`).
    var deepgramApiKey: String = "" {
        didSet { persistCredential(deepgramApiKey, for: "deepgram_api_key") }
    }

    var llmEngine: LLMEngine = .claude { didSet { persist("llm_engine", llmEngine.rawValue) } }

    var llmApiKey: String = "" {
        didSet { persistCredential(llmApiKey, for: "llm_api_key") }
    }

    var llmProvider: LLMProvider = .openrouter {
        didSet {
            storeCopiedModelSelections()
            persist("llm_provider", llmProvider.rawValue)
        }
    }

    var openRouterApiKey: String = "" {
        didSet { persistCredential(openRouterApiKey, for: "openrouter_api_key") }
    }

    /// Final-notes model (insights + sentiment after a recording) for OpenRouter.
    var llmModel: String = "google/gemini-2.5-flash" {
        didSet {
            storeCopiedModelSelections()
            persist("llm_model", llmModel)
        }
    }

    /// Automatic live-notes model for OpenRouter. Copied once from `llmModel` on upgrade,
    /// then independent, so changing the final model never reprices live notes.
    var liveLLMModel: String = "google/gemini-2.5-flash" {
        didSet {
            persist("live_llm_model", liveLLMModel)
            if !isLoading { liveModelStored = true }
        }
    }

    /// Model name for the Local LLM provider, kept apart so switching providers never
    /// overwrites the OpenRouter selections.
    var localLLMModel: String = "" {
        didSet {
            persist("local_llm_model", localLLMModel)
            if !isLoading { localModelStored = true }
        }
    }

    func model(for role: LLMRole) -> String {
        if llmProvider == .local { return localLLMModel }
        return role == .live ? liveLLMModel : llmModel
    }

    var localLLMBaseURL: String = "http://localhost:11434/v1" {
        didSet { persist("local_llm_base_url", localLLMBaseURL) }
    }

    // MARK: - Pricing (USD). Defaults mirror python-worker/app/postprocess/pricing.py.
    var sttRateAssemblyAI: Double = 0.0035 { didSet { persist("stt_rate_assemblyai", String(sttRateAssemblyAI)) } }
    var sttRateDeepgram: Double = 0.0043 { didSet { persist("stt_rate_deepgram", String(sttRateDeepgram)) } }
    var sttRateOpenAI: Double = 0.0060 { didSet { persist("stt_rate_openai", String(sttRateOpenAI)) } }
    var sttRateGroq: Double = 0.0007 { didSet { persist("stt_rate_groq", String(sttRateGroq)) } }
    var llmFallbackRatePer1M: Double = 3.00 { didSet { persist("llm_fallback_rate_per_1m", String(llmFallbackRatePer1M)) } }

    /// STT $/min keyed by the worker's provider names, for the JobRequest.
    var sttRatesPerMin: [String: Double] {
        [
            "assemblyai": sttRateAssemblyAI,
            "deepgram": sttRateDeepgram,
            "openai": sttRateOpenAI,
            "groq": sttRateGroq,
            "local_whisper": 0.0,
        ]
    }

    func resetPricingToDefaults() {
        sttRateAssemblyAI = 0.0035
        sttRateDeepgram = 0.0043
        sttRateOpenAI = 0.0060
        sttRateGroq = 0.0007
        llmFallbackRatePer1M = 3.00
    }

    var outputDirectory: String = defaultOutputDirectory { didSet { persist("output_directory", outputDirectory) } }
    var obsidianExportDirectory: String = "" { didSet { persist("obsidian_export_directory", obsidianExportDirectory) } }
    var obsidianFolderPattern: String = "_meetings/{YYYY-MM}/" { didSet { persist("obsidian_folder_pattern", obsidianFolderPattern) } }
    var autoProcessOnStop: Bool = true { didSet { persist("auto_process_on_stop", String(autoProcessOnStop)) } }
    var keepSeparateMicTrack: Bool = false { didSet { persist("keep_separate_mic_track", String(keepSeparateMicTrack)) } }
    var diarizationModelsReady: Bool = false { didSet { persist("diarization_models_ready", String(diarizationModelsReady)) } }
    var emotionModelsReady: Bool = false { didSet { persist("emotion_models_ready", String(emotionModelsReady)) } }
    var markdownProfile: MarkdownProfile = .meetingNotes { didSet { persist("markdown_profile", markdownProfile.rawValue) } }

    private let database: AppDatabase
    private let credentialStore: any CredentialStore
    @ObservationIgnored private var isLoading = true
    @ObservationIgnored private var liveModelStored = false
    @ObservationIgnored private var localModelStored = false
    private static let logger = Logger(
        subsystem: "com.callcapture.app",
        category: "SettingsManager"
    )

    /// Creates the settings manager and loads persisted values.
    ///
    /// - Parameter database: The GRDB-backed application database.
    init(database: AppDatabase, credentialStore: any CredentialStore = KeychainCredentialStore()) {
        self.database = database
        self.credentialStore = credentialStore
        let rows = loadAll()
        // Settings written before the per-role models existed: copy in memory now (bootstrap
        // never writes), and store the copies before the first edit that could change them.
        liveModelStored = rows["live_llm_model"] != nil
        localModelStored = rows["local_llm_model"] != nil
        if !liveModelStored { liveLLMModel = llmModel }
        if !localModelStored, llmProvider == .local { localLLMModel = llmModel }
        isLoading = false
    }

    // MARK: - Private Helpers

    var credentialsLocked: Bool { !credentialStore.lockedAccounts.isEmpty }

    /// Only the explicit Unlock action may request Keychain authentication.
    func unlockCredentials() throws {
        let locked = credentialStore.lockedAccounts
        let wasLoading = isLoading
        isLoading = true
        defer { isLoading = wasLoading }
        for (account, path) in [
            ("remote_api_key", \SettingsManager.remoteApiKey),
            ("assemblyai_api_key", \SettingsManager.assemblyAIApiKey),
            ("deepgram_api_key", \SettingsManager.deepgramApiKey),
            ("llm_api_key", \SettingsManager.llmApiKey),
            ("openrouter_api_key", \SettingsManager.openRouterApiKey),
        ] {
            guard locked.contains(account) else { continue }
            let value = try credentialStore.unlock(for: account)
            if !value.isEmpty { self[keyPath: path] = value }
        }
    }

    func credentialIsLocked(_ account: String) -> Bool { credentialStore.lockedAccounts.contains(account) }

    private static var defaultOutputDirectory: String {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        return appSupport
            .appendingPathComponent("CallCapture", isDirectory: true)
            .path
    }

    /// Persists in-memory upgrade copies before an edit that would otherwise change them.
    private func storeCopiedModelSelections() {
        guard !isLoading else { return }
        if !liveModelStored { liveModelStored = true; persist("live_llm_model", liveLLMModel) }
        if !localModelStored, !localLLMModel.isEmpty { localModelStored = true; persist("local_llm_model", localLLMModel) }
    }

    private func persistCredential(_ value: String, for key: String) {
        guard !isLoading else { return }
        credentialStore.save(value, for: key)
        persist(key, "keychain")
    }

    private func persist(_ key: String, _ value: String) {
        guard !isLoading else { return }
        do {
            try database.dbPool.write { db in
                try db.execute(
                    sql: "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)",
                    arguments: [key, value]
                )
            }
        } catch {
            Self.logger.error("Failed to persist setting '\(key)': \(error)")
        }
    }

    @discardableResult
    private func loadAll() -> [String: String] {
        let rows: [String: String]
        do {
            rows = try database.dbPool.read { db in
                var result: [String: String] = [:]
                let cursor = try Row.fetchCursor(db, sql: "SELECT key, value FROM settings")
                while let row = try cursor.next() {
                    let key: String = row["key"]
                    let value: String = row["value"]
                    result[key] = value
                }
                return result
            }
        } catch {
            Self.logger.error("Failed to load settings: \(error)")
            return [:]
        }

        if let raw = rows["default_engine"], let val = TranscriptionEngine(rawValue: raw) { defaultEngine = val }
        if let raw = rows["whisper_model"], let val = WhisperModel(rawValue: raw) { whisperModel = val }
        if let raw = rows["remote_provider"], let val = RemoteProvider(rawValue: raw) { remoteProvider = val }
        if let raw = rows["llm_engine"], let val = LLMEngine(rawValue: raw) { llmEngine = val }
        if let raw = rows["output_directory"], !raw.isEmpty { outputDirectory = raw }
        if let raw = rows["obsidian_export_directory"] { obsidianExportDirectory = raw }
        if let raw = rows["obsidian_folder_pattern"], !raw.isEmpty { obsidianFolderPattern = raw }
        if let raw = rows["auto_process_on_stop"] { autoProcessOnStop = raw == "true" }
        if let raw = rows["keep_separate_mic_track"] { keepSeparateMicTrack = raw == "true" }
        if let raw = rows["diarization_models_ready"] { diarizationModelsReady = raw == "true" }
        if let raw = rows["emotion_models_ready"] { emotionModelsReady = raw == "true" }
        if let raw = rows["markdown_profile"], let val = MarkdownProfile(rawValue: raw) { markdownProfile = val }
        if let raw = rows["llm_provider"], let val = LLMProvider(rawValue: raw) { llmProvider = val }
        if let raw = rows["llm_model"], !raw.isEmpty { llmModel = LLMModelCatalog.current(raw) }
        if let raw = rows["live_llm_model"], !raw.isEmpty { liveLLMModel = LLMModelCatalog.current(raw) }
        if let raw = rows["local_llm_model"] { localLLMModel = raw }
        if let raw = rows["local_llm_base_url"], !raw.isEmpty { localLLMBaseURL = raw }
        if let raw = rows["stt_rate_assemblyai"], let v = Double(raw) { sttRateAssemblyAI = v }
        if let raw = rows["stt_rate_deepgram"], let v = Double(raw) { sttRateDeepgram = v }
        if let raw = rows["stt_rate_openai"], let v = Double(raw) { sttRateOpenAI = v }
        if let raw = rows["stt_rate_groq"], let v = Double(raw) { sttRateGroq = v }
        if let raw = rows["llm_fallback_rate_per_1m"], let v = Double(raw) { llmFallbackRatePer1M = v }

        // API keys live in Keychain, not SQLite.
        remoteApiKey = credentialStore.load(for: "remote_api_key")
        assemblyAIApiKey = credentialStore.load(for: "assemblyai_api_key")
        deepgramApiKey = credentialStore.load(for: "deepgram_api_key")
        llmApiKey = credentialStore.load(for: "llm_api_key")
        openRouterApiKey = credentialStore.load(for: "openrouter_api_key")

        Self.logger.info("Settings loaded (\(rows.count) persisted keys)")
        return rows
    }
}
