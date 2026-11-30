import Foundation
import Security
import BambuDryCore

/// On-disk app config. Printer name, serial, and LAN IP live here.
/// The access code and every heater-policy field (enabled, thresholds,
/// run-during-print, anti-cycle times) live in the Keychain, not in this file.
/// A same-user process can rewrite `config.json`; it cannot rewrite the
/// Keychain item without the user approving a prompt.
struct AppConfig: Codable, Equatable {
    var printerName: String
    var serial: String
    var lanIP: String
    /// Map AMS id (0, 128, 129…) → settings.
    var amsSettings: [String: AutoDrySettings]
    var defaultSettings: AutoDrySettings

    static let empty = AppConfig(
        printerName: "My Bambu Printer",
        serial: "",
        lanIP: "",
        amsSettings: [:],
        // Use AutoDrySettings's own defaults — single source of truth.
        defaultSettings: AutoDrySettings())
}

extension AppConfig {
    func settings(forAmsId id: Int) -> AutoDrySettings {
        amsSettings[String(id)] ?? defaultSettings
    }
    mutating func setSettings(_ s: AutoDrySettings, forAmsId id: Int) {
        amsSettings[String(id)] = s
    }
    mutating func apply(_ policy: HeaterCommandPolicy) {
        defaultSettings = policy.defaultSettings
        amsSettings = policy.amsSettings
    }
}

/// Config loaded from disk with heater policy already resolved.
struct LoadedConfig {
    var config: AppConfig
    /// False when the Keychain read failed. `config`'s heater policy is a
    /// session fallback and must not be written back over the stored record.
    var mayPersist: Bool
}

/// Authoritative heater policy currently in the Keychain.
enum StoredCommandPolicy {
    case missing
    case loaded(HeaterCommandPolicy)
}

enum Storage {
    static let configURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("BambuDry", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }()

    static func loadConfig() -> LoadedConfig? {
        guard let data = try? Data(contentsOf: configURL),
              var config = try? JSONDecoder().decode(AppConfig.self, from: data) else { return nil }
        // Heater flags in this file are a cache at best. Replace them from the
        // Keychain before any caller can connect or publish. A failed read
        // still forces auto-dry off, but marks the result non-persistent so
        // launch cannot overwrite the real record once the Keychain unlocks.
        let state: LaunchHeaterState
        do {
            let lookup = try readSecret(forSerial: config.serial)
            state = KeychainPrinterSecret.launchHeaterState(lookup: .success(lookup))
        } catch let error as PrinterSecretLookupFailure {
            state = KeychainPrinterSecret.launchHeaterState(lookup: .failure(error))
        } catch {
            state = LaunchHeaterState(
                policy: KeychainPrinterSecret.commandPolicy(from: nil),
                mayPersist: false)
        }
        config.apply(state.policy)
        return LoadedConfig(config: config, mayPersist: state.mayPersist)
    }

    /// Re-read heater policy. Throws when the Keychain cannot be read, so a
    /// caller cannot confuse "locked" with "no record" and write defaults over it.
    static func storedCommandPolicy(forSerial serial: String) throws -> StoredCommandPolicy {
        switch try readSecret(forSerial: serial) {
        case .missing:
            return .missing
        case .found(let secret):
            return .loaded(KeychainPrinterSecret.commandPolicy(from: secret))
        }
    }

    static func saveConfig(_ config: AppConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: configURL, options: .atomic)
        try syncHeaterPolicy(with: config)
    }

    // MARK: - Keychain (access code)

    private static let keychainService = "dev.lcCode.BambuDry"

    /// Insert or replace the Keychain item for `serial`.
    ///
    /// Update (rather than delete + add) keeps the item's existing ACL, so
    /// another same-user process still cannot read it, and avoids a window
    /// where the access code is missing. A new item gets the same
    /// after-first-unlock accessibility the access code has always used.
    static func saveRecord(_ record: KeychainPrinterRecord, forSerial serial: String) throws {
        let account = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        var stored = record
        stored.accessCode = record.accessCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty, !stored.accessCode.isEmpty else {
            throw NSError(domain: "Keychain", code: Int(errSecParam))
        }
        let data = try KeychainPrinterSecret.encode(stored)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw NSError(domain: "Keychain", code: Int(updateStatus))
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw NSError(domain: "Keychain", code: Int(addStatus))
        }
    }

    /// Read the item, distinguishing "no item yet" from "Keychain unavailable".
    /// A locked Keychain must not look like a missing item: the caller would
    /// otherwise skip the update and report the heater change as saved.
    private static func readSecret(forSerial serial: String) throws -> PrinterSecretLookup {
        let account = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty else { return .missing }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let decoded: KeychainPrinterSecret?
        if status == errSecSuccess, let data = result as? Data {
            decoded = KeychainPrinterSecret.decode(data)
        } else {
            decoded = nil
        }
        return try KeychainPrinterSecret.interpretKeychainRead(
            status: status,
            itemNotFound: errSecItemNotFound,
            success: errSecSuccess,
            decoded: decoded).get()
    }

    static func loadSecret(forSerial serial: String) -> KeychainPrinterSecret? {
        switch try? readSecret(forSerial: serial) {
        case .found(let secret):
            return secret
        case .missing, nil:
            return nil
        }
    }

    static func loadAccessCode(forSerial serial: String) -> String? {
        loadSecret(forSerial: serial)?.accessCode
    }

    /// Copy heater policy into the Keychain item when one already exists.
    ///
    /// Creates nothing: until the user has stored an access code there is no
    /// privileged record to attach policy to, and a file-only policy must not
    /// become trusted later. A legacy access-code item is upgraded in place
    /// to the versioned record, using the policy already resolved for `config`
    /// (safe defaults on the first launch after this fix).
    private static func syncHeaterPolicy(with config: AppConfig) throws {
        switch try readSecret(forSerial: config.serial) {
        case .found(.record(let existing)):
            guard existing.defaultSettings != config.defaultSettings
                    || existing.amsSettings != config.amsSettings else { return }
            try saveRecord(KeychainPrinterRecord(
                accessCode: existing.accessCode,
                defaultSettings: config.defaultSettings,
                amsSettings: config.amsSettings), forSerial: config.serial)
        case .found(.legacyAccessCode(let code)):
            try saveRecord(KeychainPrinterRecord(
                accessCode: code,
                defaultSettings: config.defaultSettings,
                amsSettings: config.amsSettings), forSerial: config.serial)
        case .missing:
            return
        }
    }

    static func deleteAccessCode(forSerial serial: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: serial,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
