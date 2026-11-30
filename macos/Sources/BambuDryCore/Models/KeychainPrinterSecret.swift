import Foundation

/// Access code plus the settings that can start or stop the AMS heater.
///
/// This is the only copy of those settings the app acts on. `config.json` is
/// writable by any other process of the same user, so its copy of `enabled`,
/// `runDuringPrint`, and the thresholds is not a command source.
public struct KeychainPrinterRecord: Equatable, Sendable {
    public var accessCode: String
    public var defaultSettings: AutoDrySettings
    public var amsSettings: [String: AutoDrySettings]

    public init(accessCode: String,
                defaultSettings: AutoDrySettings = AutoDrySettings(),
                amsSettings: [String: AutoDrySettings] = [:]) {
        self.accessCode = accessCode
        self.defaultSettings = defaultSettings
        self.amsSettings = amsSettings
    }
}

/// Heater settings the orchestrator is allowed to act on.
public struct HeaterCommandPolicy: Equatable, Sendable {
    public var defaultSettings: AutoDrySettings
    public var amsSettings: [String: AutoDrySettings]

    public init(defaultSettings: AutoDrySettings = AutoDrySettings(),
                amsSettings: [String: AutoDrySettings] = [:]) {
        self.defaultSettings = defaultSettings
        self.amsSettings = amsSettings
    }
}

/// Keychain payload for one printer.
///
/// `.record` is a versioned blob this app wrote, and its heater fields are
/// authoritative. `.legacyAccessCode` is the pre-fix item that stored only the
/// access code; it must not be paired with heater flags from disk, because
/// that disk file is exactly what another same-user process can rewrite.
/// Result of reading the printer secret. A missing item is not a failure:
/// there is nothing to update until the user stores an access code. A failed
/// read is a failure, because treating it as missing would report a heater
/// change as saved when the Keychain still holds the previous policy.
public enum PrinterSecretLookup: Equatable, Sendable {
    case missing
    case found(KeychainPrinterSecret)
}

/// Heater policy resolved at launch, and whether it is safe to write back.
public struct LaunchHeaterState: Equatable, Sendable {
    public var policy: HeaterCommandPolicy
    public var mayPersist: Bool

    public init(policy: HeaterCommandPolicy, mayPersist: Bool) {
        self.policy = policy
        self.mayPersist = mayPersist
    }
}

public enum PrinterSecretLookupFailure: Error, Equatable, LocalizedError {
    case unavailable(status: Int32)
    case undecodable

    public var errorDescription: String? {
        switch self {
        case .unavailable(let status):
            return "Keychain couldn’t be read (error \(status)). Heater settings were not saved."
        case .undecodable:
            return "The saved printer secret couldn’t be read. Heater settings were not saved."
        }
    }
}

public enum KeychainPrinterSecret: Equatable, Sendable {
    public static let currentVersion = 1

    case record(KeychainPrinterRecord)
    case legacyAccessCode(String)

    public var accessCode: String {
        switch self {
        case .record(let record):
            return record.accessCode
        case .legacyAccessCode(let code):
            return code
        }
    }

    public static func decode(_ data: Data) -> KeychainPrinterSecret? {
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data) {
            let code = envelope.accessCode.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { return nil }
            if envelope.v == currentVersion {
                return .record(KeychainPrinterRecord(
                    accessCode: code,
                    defaultSettings: envelope.defaultSettings,
                    amsSettings: envelope.amsSettings))
            }
            // A newer (or corrupt) version still carries the access code, but
            // its policy schema is not one this build knows how to honor.
            return .legacyAccessCode(code)
        }

        guard let raw = String(data: data, encoding: .utf8) else { return nil }
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // A JSON object that is not our envelope is not an access code, and
        // it is not trusted policy either.
        guard !code.isEmpty, !code.hasPrefix("{") else { return nil }
        return .legacyAccessCode(code)
    }

    public static func encode(_ record: KeychainPrinterRecord) throws -> Data {
        let code = record.accessCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let envelope = Envelope(
            v: currentVersion,
            accessCode: code,
            defaultSettings: record.defaultSettings,
            amsSettings: record.amsSettings)
        return try JSONEncoder().encode(envelope)
    }

    /// Classify a Keychain read. `itemNotFound` and `success` are the Security
    /// status codes; this package does not import Security.
    public static func interpretKeychainRead(
        status: Int32,
        itemNotFound: Int32,
        success: Int32,
        decoded: KeychainPrinterSecret?
    ) -> Result<PrinterSecretLookup, PrinterSecretLookupFailure> {
        if status == itemNotFound {
            return .success(.missing)
        }
        if status == success {
            guard let decoded else { return .failure(.undecodable) }
            return .success(.found(decoded))
        }
        return .failure(.unavailable(status: status))
    }

    /// What launch may do with a Keychain read.
    ///
    /// A failed read still yields auto-dry off for this session, but
    /// `mayPersist` is false. Writing that fallback back would replace a real
    /// record once the Keychain can be read again.
    public static func launchHeaterState(
        lookup: Result<PrinterSecretLookup, PrinterSecretLookupFailure>
    ) -> LaunchHeaterState {
        switch lookup {
        case .success(.missing):
            return LaunchHeaterState(policy: commandPolicy(from: nil), mayPersist: true)
        case .success(.found(let secret)):
            return LaunchHeaterState(policy: commandPolicy(from: secret), mayPersist: true)
        case .failure:
            return LaunchHeaterState(policy: commandPolicy(from: nil), mayPersist: false)
        }
    }

    /// Policy that may gate heater commands.
    ///
    /// Disk settings are intentionally not an argument. A missing secret, a
    /// legacy access-code item, or an unrecognized payload all yield auto-dry
    /// off. Only a versioned record written by this app can enable drying.
    public static func commandPolicy(from secret: KeychainPrinterSecret?) -> HeaterCommandPolicy {
        switch secret {
        case .record(var record):
            record.defaultSettings.sanitize()
            for (id, var settings) in record.amsSettings {
                settings.sanitize()
                record.amsSettings[id] = settings
            }
            return HeaterCommandPolicy(
                defaultSettings: record.defaultSettings,
                amsSettings: record.amsSettings)
        case .legacyAccessCode, nil:
            return HeaterCommandPolicy()
        }
    }
}

private struct Envelope: Codable {
    var v: Int
    var accessCode: String
    var defaultSettings: AutoDrySettings
    var amsSettings: [String: AutoDrySettings]

    enum CodingKeys: String, CodingKey {
        case v
        case accessCode
        case defaultSettings
        case amsSettings
    }

    init(v: Int,
         accessCode: String,
         defaultSettings: AutoDrySettings,
         amsSettings: [String: AutoDrySettings]) {
        self.v = v
        self.accessCode = accessCode
        self.defaultSettings = defaultSettings
        self.amsSettings = amsSettings
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        v = try container.decode(Int.self, forKey: .v)
        accessCode = try container.decode(String.self, forKey: .accessCode)
        defaultSettings = try container.decodeIfPresent(AutoDrySettings.self, forKey: .defaultSettings)
            ?? AutoDrySettings()
        amsSettings = try container.decodeIfPresent([String: AutoDrySettings].self, forKey: .amsSettings)
            ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(v, forKey: .v)
        try container.encode(accessCode, forKey: .accessCode)
        try container.encode(defaultSettings, forKey: .defaultSettings)
        try container.encode(amsSettings, forKey: .amsSettings)
    }
}
