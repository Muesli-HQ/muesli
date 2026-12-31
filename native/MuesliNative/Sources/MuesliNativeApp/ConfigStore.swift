import Foundation
import MuesliCore
import os

/// The I/O queue owns the codecs and credential baseline. Status reads never wait on disk.
final class ConfigStore: @unchecked Sendable {
    private let io = DispatchQueue(label: "com.muesli.config-store", qos: .userInitiated)
    private let lastError = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let configURL: URL
    private let openRouterCredentialStore: OpenRouterCredentialStore
    let credentialVault: any CredentialVault
    private var savedCredentials: ConfigCredentials?
    private(set) var credentialStorageError: String? {
        get { lastError.withLock { $0 } }
        set { lastError.withLock { $0 = newValue } }
    }
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(supportDirectory: URL = AppIdentity.supportDirectoryURL, vault: (any CredentialVault)? = nil) {
        let vault = vault ?? KeychainCredentialVault(supportDirectory: supportDirectory)
        self.credentialVault = vault
        self.configURL = supportDirectory.appendingPathComponent("config.json")
        self.openRouterCredentialStore = OpenRouterCredentialStore(supportDirectory: supportDirectory, vault: vault)
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    }

    func load() -> AppConfig {
        io.sync { loadOnQueue() }
    }

    private func loadOnQueue() -> AppConfig {
        ensureDirectory()
        // A failed reload must not leave an earlier credential snapshot trusted
        // while the caller receives a sanitized configuration without those keys.
        savedCredentials = nil
        let data = try? Data(contentsOf: configURL)
        var config = data.flatMap { try? decoder.decode(AppConfig.self, from: $0) } ?? AppConfig()
        let hadLegacyOpenRouterKey = !config.openRouterAPIKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        migrateLegacyOpenRouterCredential(in: &config)
        let legacy = credentials(in: config)
        do {
            if let data = try credentialVault.read(ConfigCredentials.account) {
                let stored = try decoder.decode(ConfigCredentials.self, from: data)
                apply(stored, to: &config)
                savedCredentials = stored
                if !legacy.isEmpty || hadLegacyOpenRouterKey { try writeSanitized(config) }
            } else if !legacy.isEmpty {
                try storeCredentials(legacy)
                try writeSanitized(config)
            } else if hadLegacyOpenRouterKey, config.openRouterAPIKey.isEmpty {
                try writeSanitized(config)
            }
            guard config.openRouterAPIKey.isEmpty else { throw CredentialVaultError.unavailable }
            credentialStorageError = nil
        } catch {
            // Migration failure preserves the existing file and in-memory keys.
            credentialStorageError = CredentialVaultError.unavailable.localizedDescription
        }
        return config
    }

    /// Observers must not authorize writes from an independently held runtime
    /// config. Only the owner's load() may hydrate this store's save baseline.
    func loadForReading() -> AppConfig {
        io.sync { ConfigStore(supportDirectory: supportDirectory(), vault: credentialVault).loadOnQueue() }
    }

    @discardableResult
    func save(_ config: AppConfig) -> Bool {
        io.sync { saveOnQueue(config) }
    }

    /// Enqueue in mutation order. The settings service waits for verified readback before replying.
    func enqueueSettingsSave(_ config: AppConfig) {
        io.async { _ = self.saveOnQueue(config) }
    }

    private func saveOnQueue(_ config: AppConfig) -> Bool {
        ensureDirectory()
        var persistedConfig = config
        migrateLegacyOpenRouterCredential(in: &persistedConfig)
        do {
            // Never write a new credential to plaintext after migration is introduced.
            guard persistedConfig.openRouterAPIKey.isEmpty else { throw CredentialVaultError.unavailable }
            try storeCredentials(credentials(in: persistedConfig))
        } catch {
            credentialStorageError = "Changes could not be saved. " + CredentialVaultError.unavailable.localizedDescription
            return false
        }
        do {
            try writeSanitized(persistedConfig)
            credentialStorageError = nil
            return true
        } catch {
            credentialStorageError = "Changes could not be saved to config.json. " + error.localizedDescription
            return false
        }
    }

    private func storeCredentials(_ value: ConfigCredentials) throws {
        if savedCredentials == nil {
            // An unread item is not an empty item. Only initialize a new store
            // after confirming absence; an existing item requires load() to
            // hydrate the caller's config before it can be replaced or cleared.
            guard try credentialVault.read(ConfigCredentials.account) == nil else {
                throw CredentialVaultError.unavailable
            }
            savedCredentials = ConfigCredentials()
        }
        guard savedCredentials != value else { return }
        if value.isEmpty {
            try credentialVault.remove(ConfigCredentials.account)
        } else {
            let data = try encoder.encode(value)
            try credentialVault.write(data, account: ConfigCredentials.account)
            guard try credentialVault.read(ConfigCredentials.account) == data else { throw CredentialVaultError.verificationFailed }
        }
        savedCredentials = value
    }

    private func credentials(in config: AppConfig) -> ConfigCredentials {
        var value = ConfigCredentials()
        value.openAI = config.openAIAPIKey; value.anthropic = config.anthropicAPIKey
        value.gemini = config.geminiAPIKey
        value.custom = config.customLLMAPIKey; value.customCommand = config.customLLMAPIKeyCommand
        value.customHeaders = config.customLLMHeaders
        return value
    }

    /// Strict readback for acknowledged settings writes. Unlike load(), this never
    /// substitutes defaults after a read failure or performs credential migration.
    func readSavedSettings() throws -> AppConfig {
        try io.sync { try decodeSavedSettings() }
    }

    func verifiedSettings() async throws -> AppConfig {
        try await withCheckedThrowingContinuation { continuation in
            io.async {
                continuation.resume(with: Result {
                    guard self.credentialStorageError == nil else {
                        throw MuesliSettings.Failure.rejected("Settings could not be saved. Check the app for details.")
                    }
                    return try self.decodeSavedSettings()
                })
            }
        }
    }

    private func decodeSavedSettings() throws -> AppConfig {
        try decoder.decode(AppConfig.self, from: Data(contentsOf: configURL))
    }

    private func apply(_ value: ConfigCredentials, to config: inout AppConfig) {
        config.openAIAPIKey = value.openAI; config.anthropicAPIKey = value.anthropic
        config.geminiAPIKey = value.gemini
        config.customLLMAPIKey = value.custom; config.customLLMAPIKeyCommand = value.customCommand
        config.customLLMHeaders = value.customHeaders
    }

    private func writeSanitized(_ config: AppConfig) throws {
        guard config.openRouterAPIKey.isEmpty else { throw CredentialVaultError.unavailable }
        var sanitized = config
        apply(ConfigCredentials(), to: &sanitized)
        let data = try encoder.encode(sanitized)
        try data.write(to: configURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    /// Moves the legacy config.json key into the scoped Keychain item. If that write fails, keep the old value in config so
    /// migration can retry without losing the user's credential.
    private func migrateLegacyOpenRouterCredential(in config: inout AppConfig) {
        let legacyKey = config.openRouterAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !legacyKey.isEmpty else { return }
        do {
            if let existingCredential = try openRouterCredentialStore.load(),
               !existingCredential.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // A dedicated credential may have been created after this stale
                // config value was written. Keep the newer destination value and
                // only remove the legacy duplicate from config.json.
                config.openRouterAPIKey = ""
                return
            }
            try openRouterCredentialStore.save(
                OpenRouterCredential(apiKey: legacyKey, userID: nil)
            )
            config.openRouterAPIKey = ""
        } catch {
            fputs("[config-store] failed to migrate OpenRouter credential\n", stderr)
        }
    }

    func configPath() -> URL {
        configURL
    }

    func supportDirectory() -> URL {
        configURL.deletingLastPathComponent()
    }

    private func ensureDirectory() {
        try? FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }
}
