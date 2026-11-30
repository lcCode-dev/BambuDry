import CryptoKit
import Foundation
import Security

/// Where a saved printer-certificate pin lives.
///
/// The pin is the SHA-256 of the leaf certificate's SubjectPublicKeyInfo.
/// It is stored separately from `config.json` because that file is writable
/// by any process running as the same user.
public protocol PrinterCertificatePinStore: Sendable {
    /// `nil` only when this serial has no saved pin. Throw if a pin may exist
    /// but cannot be read — callers must not treat that as a first connection.
    func fingerprint(forSerial serial: String) throws -> String?
    func saveFingerprint(_ fingerprint: String, forSerial serial: String) throws
}

public enum PrinterCertificatePinStoreError: Error, CustomStringConvertible {
    case invalidFingerprint
    case keychainStatus(OSStatus)

    public var description: String {
        switch self {
        case .invalidFingerprint:
            return "Printer certificate fingerprint is not a SHA-256 hex string"
        case .keychainStatus(let status):
            return "Keychain error \(status) while using the printer certificate pin"
        }
    }
}

/// Login-keychain pin, keyed by printer serial.
///
/// Same accessibility as the LAN access code. The item is created by this
/// app, so other processes cannot replace it without a keychain prompt.
///
/// The menu-bar app and the CLI use different services. The app treats any
/// pin it can read as user-confirmed, so a CLI trust-on-first-use write must
/// not land in `appService`.
public struct KeychainPrinterCertificatePinStore: PrinterCertificatePinStore, Sendable {
    public static let appService = "dev.lcCode.BambuDry.printer-cert"
    public static let cliService = "dev.lcCode.BambuDry.printer-cert.cli"
    /// App pin. Prefer `appService` at call sites that need to name it.
    public static let service = appService

    private let serviceName: String
    private let label: String

    public init(service: String = appService, label: String = "BambuDry printer certificate") {
        self.serviceName = service
        self.label = label
    }

    public func fingerprint(forSerial serial: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: serial,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw PrinterCertificatePinStoreError.keychainStatus(status)
        }
        guard let data = result as? Data, let text = String(data: data, encoding: .utf8) else {
            throw PrinterCertificatePinStoreError.invalidFingerprint
        }
        return text
    }

    public func saveFingerprint(_ fingerprint: String, forSerial serial: String) throws {
        guard let normalized = PrinterTLSPin.normalizeFingerprint(fingerprint) else {
            throw PrinterCertificatePinStoreError.invalidFingerprint
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: serial,
        ]
        let data = Data(normalized.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw PrinterCertificatePinStoreError.keychainStatus(updateStatus)
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecAttrLabel as String] = label
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw PrinterCertificatePinStoreError.keychainStatus(addStatus)
        }
    }
}

public enum PrinterCertificatePinMode: Sendable {
    /// Remember the first key seen. The store must not be the one the app
    /// reads: the app treats every saved pin as user-confirmed.
    case trustOnFirstUse
    /// Accept only a pin the user has already confirmed. The app uses this so
    /// launch-time auto-connect cannot send the Keychain access code to a
    /// peer it has never been told to trust.
    case requireConfirmedPin
}

/// SPKI SHA-256 trust decision for a Bambu printer leaf certificate.
enum PrinterTLSPin {
    enum Decision: Equatable {
        case accept
        case acceptAndPin(fingerprint: String)
        case needsConfirmation(fingerprint: String)
        case rejectUnreadable
        case rejectMismatch(presented: String, expected: String)
        case rejectPinUnavailable
    }

    /// Lowercase 64-char SHA-256 hex. Colons and whitespace are ignored.
    static func normalizeFingerprint(_ raw: String) -> String? {
        var hex = ""
        hex.reserveCapacity(64)
        for character in raw.lowercased() {
            if character == ":" || character.isWhitespace { continue }
            guard character.isHexDigit else { return nil }
            hex.append(character)
        }
        guard hex.count == 64 else { return nil }
        return hex
    }

    /// SHA-256 of the leaf SubjectPublicKeyInfo (the DER `openssl pkey -pubin -outform DER` emits).
    static func spkiSHA256Hex(certificateDER: Data) -> String? {
        guard let spki = subjectPublicKeyInfoDER(certificateDER: certificateDER) else { return nil }
        let digest = SHA256.hash(data: spki)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func leafCertificateDER(in trust: SecTrust) -> Data? {
        // A missing chain is unreadable. CFArrayGetCount crashes on NULL, so
        // refuse the peer instead of falling through when the copy fails.
        guard let chain = SecTrustCopyCertificateChain(trust) as CFArray? else { return nil }
        if let certificates = chain as? [SecCertificate], let leaf = certificates.first {
            return SecCertificateCopyData(leaf) as Data
        }
        // Index 0 is the leaf. Fall back to the CF array when Swift bridging
        // does not produce `[SecCertificate]`.
        guard CFArrayGetCount(chain) > 0, let raw = CFArrayGetValueAtIndex(chain, 0) else { return nil }
        let leaf = Unmanaged<SecCertificate>.fromOpaque(raw).takeUnretainedValue()
        return SecCertificateCopyData(leaf) as Data
    }

    static func evaluate(certificateDER: Data?,
                         serial: String,
                         store: any PrinterCertificatePinStore,
                         mode: PrinterCertificatePinMode) -> Decision {
        let presented = certificateDER.flatMap { spkiSHA256Hex(certificateDER: $0) }
        let stored: String?
        do {
            stored = try store.fingerprint(forSerial: serial)
        } catch {
            return .rejectPinUnavailable
        }
        switch compare(presentedFingerprint: presented, storedFingerprint: stored) {
        case .match:
            return .accept
        case .unreadable:
            return .rejectUnreadable
        case .mismatch(let presentedFingerprint, let expected):
            return .rejectMismatch(presented: presentedFingerprint, expected: expected)
        case .unseen(let fingerprint):
            switch mode {
            case .requireConfirmedPin:
                return .needsConfirmation(fingerprint: fingerprint)
            case .trustOnFirstUse:
                return persistFirstUse(fingerprint, serial: serial, store: store)
            }
        }
    }

    private enum Comparison: Equatable {
        case match
        case unseen(fingerprint: String)
        case unreadable
        case mismatch(presented: String, expected: String)
    }

    private static func compare(presentedFingerprint: String?, storedFingerprint: String?) -> Comparison {
        guard let presented = presentedFingerprint.flatMap(normalizeFingerprint) else {
            return .unreadable
        }
        guard let storedRaw = storedFingerprint else {
            return .unseen(fingerprint: presented)
        }
        guard let stored = normalizeFingerprint(storedRaw) else {
            return .mismatch(presented: presented, expected: storedRaw)
        }
        if stored == presented {
            return .match
        }
        return .mismatch(presented: presented, expected: stored)
    }

    /// Save, then read back. A connection is allowed only when the pin that
    /// will be enforced next time is the key we just saw.
    private static func persistFirstUse(_ fingerprint: String,
                                        serial: String,
                                        store: any PrinterCertificatePinStore) -> Decision {
        do {
            try store.saveFingerprint(fingerprint, forSerial: serial)
            let saved = try store.fingerprint(forSerial: serial).flatMap(normalizeFingerprint)
            guard saved == fingerprint else { return .rejectPinUnavailable }
            return .acceptAndPin(fingerprint: fingerprint)
        } catch {
            return .rejectPinUnavailable
        }
    }

    // MARK: - X.509 SubjectPublicKeyInfo

    /// Walks a certificate far enough to slice out subjectPublicKeyInfo.
    /// Returns the full TLV (tag, length, and value), not the inner bytes.
    private static func subjectPublicKeyInfoDER(certificateDER: Data) -> Data? {
        guard let certificate = DER.readTLV(certificateDER, 0), certificate.tag == 0x30 else { return nil }
        guard let tbs = DER.readTLV(certificate.content, 0), tbs.tag == 0x30 else { return nil }
        var offset = 0
        guard let first = DER.readTLV(tbs.content, 0) else { return nil }
        if first.tag == 0xA0 {
            offset = first.totalLength
        }
        guard let serial = DER.readTLV(tbs.content, offset), serial.tag == 0x02 else { return nil }
        offset += serial.totalLength
        for _ in 0..<4 {
            guard let field = DER.readTLV(tbs.content, offset), field.tag == 0x30 else { return nil }
            offset += field.totalLength
        }
        guard let spki = DER.readTLV(tbs.content, offset), spki.tag == 0x30 else { return nil }
        let end = offset + spki.totalLength
        guard end <= tbs.content.count else { return nil }
        return tbs.content.subdata(in: offset..<end)
    }

    private struct DER {
        struct TLV {
            let tag: UInt8
            let content: Data
            let totalLength: Int
        }

        static func readTLV(_ data: Data, _ offset: Int) -> TLV? {
            guard offset >= 0, offset < data.count else { return nil }
            let tag = data[offset]
            if (tag & 0x1F) == 0x1F { return nil }
            var cursor = offset + 1
            guard cursor < data.count else { return nil }
            let first = data[cursor]
            cursor += 1
            let length: Int
            if first < 0x80 {
                length = Int(first)
            } else {
                let nbytes = Int(first & 0x7F)
                guard nbytes > 0, nbytes <= 3, nbytes <= data.count, cursor <= data.count - nbytes else {
                    return nil
                }
                var value = 0
                for _ in 0..<nbytes {
                    value = (value << 8) | Int(data[cursor])
                    cursor += 1
                }
                length = value
            }
            guard cursor <= data.count, length <= data.count - cursor else { return nil }
            return TLV(tag: tag,
                       content: data.subdata(in: cursor..<(cursor + length)),
                       totalLength: (cursor + length) - offset)
        }
    }
}
