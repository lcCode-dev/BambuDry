import CryptoKit
import XCTest
@testable import BambuDryCore

final class PrinterTLSPinTests: XCTestCase {

    // openssl x509 -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256
    private let v1SPKI = "17e09bdd962d38510b0ab10a785cc5f9fe4c0bd54b71dd6a28f69d8cc9950cf7"
    private let v3SPKI = "b2075a78a0af10f6ae55e7675b060b4e40bb3aec7cf94f42d70ceca2ac77b305"

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "der"))
        return try Data(contentsOf: url)
    }

    func testV1CertificateSPKIMatchesOpenSSL() throws {
        let der = try fixture("printer-v1")
        XCTAssertEqual(PrinterTLSPin.spkiSHA256Hex(certificateDER: der), v1SPKI)
        XCTAssertNotEqual(sha256Hex(der), v1SPKI)
    }

    func testV3CertificateSPKIMatchesOpenSSL() throws {
        let der = try fixture("printer-v3")
        XCTAssertEqual(PrinterTLSPin.spkiSHA256Hex(certificateDER: der), v3SPKI)
        XCTAssertNotEqual(sha256Hex(der), v3SPKI)
    }

    func testTrailingBytesDoNotChangeThePin() throws {
        var der = try fixture("printer-v1")
        der.append(0x00)
        XCTAssertEqual(PrinterTLSPin.spkiSHA256Hex(certificateDER: der), v1SPKI)
    }

    func testTruncatedAndEmptyCertificatesAreUnreadable() throws {
        var der = try fixture("printer-v3")
        der.removeLast()
        XCTAssertNil(PrinterTLSPin.spkiSHA256Hex(certificateDER: der))
        XCTAssertNil(PrinterTLSPin.spkiSHA256Hex(certificateDER: Data()))
        XCTAssertNil(PrinterTLSPin.spkiSHA256Hex(certificateDER: Data([0x30, 0x03, 0x02, 0x01, 0x01])))
    }

    func testNormalizeAcceptsColonSeparatedAndRejectsGarbage() {
        let colon = v1SPKI.enumerated().map { index, character in
            index > 0 && index.isMultiple(of: 2) ? ":\(character)" : String(character)
        }.joined()
        XCTAssertEqual(PrinterTLSPin.normalizeFingerprint(colon.uppercased()), v1SPKI)
        XCTAssertEqual(PrinterTLSPin.normalizeFingerprint("  \(v1SPKI)  "), v1SPKI)
        XCTAssertNil(PrinterTLSPin.normalizeFingerprint(String(v1SPKI.dropLast())))
        XCTAssertNil(PrinterTLSPin.normalizeFingerprint(v1SPKI + "aa"))
        XCTAssertNil(PrinterTLSPin.normalizeFingerprint(v1SPKI.replacingOccurrences(of: "a", with: "g")))
    }

    func testAppModeDoesNotPinOrSendOnFirstSight() throws {
        let store = MemoryPinStore()
        let decision = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v1"),
                                              serial: "01S00C123456789A",
                                              store: store,
                                              mode: .requireConfirmedPin)
        XCTAssertEqual(decision, .needsConfirmation(fingerprint: v1SPKI))
        XCTAssertTrue(store.pins.isEmpty)
    }

    func testConfirmedPinAcceptsOnlyThatKey() throws {
        let store = MemoryPinStore()
        store.pins["serial-a"] = v1SPKI.uppercased()
        let same = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v1"),
                                          serial: "serial-a",
                                          store: store,
                                          mode: .requireConfirmedPin)
        XCTAssertEqual(same, .accept)

        let other = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v3"),
                                           serial: "serial-a",
                                           store: store,
                                           mode: .requireConfirmedPin)
        XCTAssertEqual(other, .rejectMismatch(presented: v3SPKI, expected: v1SPKI))
        XCTAssertEqual(store.pins["serial-a"], v1SPKI.uppercased())
    }

    func testPinsAreScopedToTheSerial() throws {
        let store = MemoryPinStore()
        store.pins["serial-a"] = v1SPKI
        let otherSerial = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v3"),
                                                 serial: "serial-b",
                                                 store: store,
                                                 mode: .requireConfirmedPin)
        XCTAssertEqual(otherSerial, .needsConfirmation(fingerprint: v3SPKI))
        XCTAssertNil(store.pins["serial-b"])
    }

    func testTrustOnFirstUsePinsThenEnforces() throws {
        let store = MemoryPinStore()
        let first = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v1"),
                                           serial: "serial-a",
                                           store: store,
                                           mode: .trustOnFirstUse)
        XCTAssertEqual(first, .acceptAndPin(fingerprint: v1SPKI))
        XCTAssertEqual(store.pins["serial-a"], v1SPKI)

        let second = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v1"),
                                            serial: "serial-a",
                                            store: store,
                                            mode: .trustOnFirstUse)
        XCTAssertEqual(second, .accept)

        let swapped = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v3"),
                                             serial: "serial-a",
                                             store: store,
                                             mode: .trustOnFirstUse)
        XCTAssertEqual(swapped, .rejectMismatch(presented: v3SPKI, expected: v1SPKI))
        XCTAssertEqual(store.pins["serial-a"], v1SPKI)
    }

    func testSaveFailureDoesNotAcceptThePeer() throws {
        let store = MemoryPinStore()
        store.saveError = TestStoreError.failed
        let decision = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v1"),
                                              serial: "serial-a",
                                              store: store,
                                              mode: .trustOnFirstUse)
        XCTAssertEqual(decision, .rejectPinUnavailable)
        XCTAssertTrue(store.pins.isEmpty)
    }

    func testReadFailureIsNotTreatedAsFirstUse() throws {
        let store = MemoryPinStore()
        store.pins["serial-a"] = v1SPKI
        store.readError = TestStoreError.failed
        let decision = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v3"),
                                              serial: "serial-a",
                                              store: store,
                                              mode: .trustOnFirstUse)
        XCTAssertEqual(decision, .rejectPinUnavailable)
        XCTAssertEqual(store.pins["serial-a"], v1SPKI)
    }

    func testPinThatDoesNotReadBackIsRefused() throws {
        let store = MemoryPinStore()
        store.rewriteOnSave = v3SPKI
        let decision = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v1"),
                                              serial: "serial-a",
                                              store: store,
                                              mode: .trustOnFirstUse)
        XCTAssertEqual(decision, .rejectPinUnavailable)
    }

    func testUnreadableCertificateDoesNotPin() {
        let store = MemoryPinStore()
        let decision = PrinterTLSPin.evaluate(certificateDER: Data([0x01, 0x02]),
                                              serial: "serial-a",
                                              store: store,
                                              mode: .trustOnFirstUse)
        XCTAssertEqual(decision, .rejectUnreadable)
        XCTAssertTrue(store.pins.isEmpty)
    }

    func testCorruptStoredPinIsAMismatch() throws {
        let store = MemoryPinStore()
        store.pins["serial-a"] = "not-a-fingerprint"
        let decision = PrinterTLSPin.evaluate(certificateDER: try fixture("printer-v1"),
                                              serial: "serial-a",
                                              store: store,
                                              mode: .requireConfirmedPin)
        XCTAssertEqual(decision, .rejectMismatch(presented: v1SPKI, expected: "not-a-fingerprint"))
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private struct TestStoreError: Error {
    static let failed = TestStoreError()
}

private final class MemoryPinStore: PrinterCertificatePinStore, @unchecked Sendable {
    var pins: [String: String] = [:]
    var saveError: Error?
    var readError: Error?
    var rewriteOnSave: String?

    func fingerprint(forSerial serial: String) throws -> String? {
        if let readError { throw readError }
        return pins[serial]
    }

    func saveFingerprint(_ fingerprint: String, forSerial serial: String) throws {
        if let saveError { throw saveError }
        pins[serial] = rewriteOnSave ?? fingerprint
    }
}
