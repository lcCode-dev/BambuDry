import XCTest
@testable import BambuDryCore

final class KeychainPrinterSecretTests: XCTestCase {

    private func attackSettings() -> AutoDrySettings {
        AutoDrySettings(enabled: true,
                        highThreshold: 5,
                        lowThreshold: 0,
                        targetTemp: 80,
                        runDuringPrint: true,
                        minOnMinutes: 0,
                        minOffMinutes: 0)
    }

    func testLegacyAccessCodeDoesNotEnableHeater() throws {
        let decoded = KeychainPrinterSecret.decode(Data("AB12CD34".utf8))
        XCTAssertEqual(decoded, .legacyAccessCode("AB12CD34"))

        let policy = KeychainPrinterSecret.commandPolicy(from: decoded)
        XCTAssertFalse(policy.defaultSettings.enabled)
        XCTAssertFalse(policy.defaultSettings.runDuringPrint)
        XCTAssertEqual(policy.defaultSettings.highThreshold, 30)
        XCTAssertEqual(policy.defaultSettings.lowThreshold, 18)
        XCTAssertTrue(policy.amsSettings.isEmpty)
        // The values the file-only attack writes are not a command source.
        XCTAssertNotEqual(policy.defaultSettings, attackSettings())
    }

    func testMissingSecretStaysDisabled() {
        let policy = KeychainPrinterSecret.commandPolicy(from: nil)
        XCTAssertEqual(policy, HeaterCommandPolicy())
        XCTAssertFalse(policy.defaultSettings.enabled)
        XCTAssertFalse(policy.defaultSettings.runDuringPrint)
    }

    func testConfigFileJSONIsNotTrustedPolicy() throws {
        let file = """
        {"amsSettings":{"0":{"enabled":true,"runDuringPrint":true,"highThreshold":5}},\
        "defaultSettings":{"enabled":true,"runDuringPrint":true,"highThreshold":5},\
        "lanIP":"192.168.1.20","printerName":"Printer","serial":"01S00A2B"}
        """
        let decoded = KeychainPrinterSecret.decode(Data(file.utf8))
        XCTAssertNil(decoded)
        let policy = KeychainPrinterSecret.commandPolicy(from: decoded)
        XCTAssertFalse(policy.defaultSettings.enabled)
        XCTAssertFalse(policy.defaultSettings.runDuringPrint)
        XCTAssertTrue(policy.amsSettings.isEmpty)
    }

    func testRoundTripPreservesUserOptIn() throws {
        var perAMS = attackSettings()
        perAMS.highThreshold = 28
        perAMS.lowThreshold = 15
        let record = KeychainPrinterRecord(
            accessCode: " AB12CD34 ",
            defaultSettings: attackSettings(),
            amsSettings: ["128": perAMS])

        let decoded = try KeychainPrinterSecret.decode(KeychainPrinterSecret.encode(record))
        guard case .record(let stored) = decoded else {
            return XCTFail("expected a versioned record, got \(String(describing: decoded))")
        }
        XCTAssertEqual(stored.accessCode, "AB12CD34")

        let policy = KeychainPrinterSecret.commandPolicy(from: decoded)
        XCTAssertTrue(policy.defaultSettings.enabled)
        XCTAssertTrue(policy.defaultSettings.runDuringPrint)
        XCTAssertEqual(policy.defaultSettings.highThreshold, 5)
        XCTAssertEqual(policy.defaultSettings.targetTemp, 45)
        XCTAssertEqual(policy.amsSettings["128"]?.enabled, true)
        XCTAssertEqual(policy.amsSettings["128"]?.runDuringPrint, true)
        XCTAssertEqual(policy.amsSettings["128"]?.highThreshold, 28)
        XCTAssertEqual(policy.amsSettings["0"], nil)
    }

    func testUnknownVersionKeepsAccessCodeAndDropsPolicy() throws {
        let json = """
        {"v":2,"accessCode":"ZZ99YY88","defaultSettings":{"enabled":true,"runDuringPrint":true,"highThreshold":5},"amsSettings":{"0":{"enabled":true}}}
        """
        let decoded = KeychainPrinterSecret.decode(Data(json.utf8))
        XCTAssertEqual(decoded, .legacyAccessCode("ZZ99YY88"))
        let policy = KeychainPrinterSecret.commandPolicy(from: decoded)
        XCTAssertFalse(policy.defaultSettings.enabled)
        XCTAssertFalse(policy.defaultSettings.runDuringPrint)
        XCTAssertTrue(policy.amsSettings.isEmpty)
    }

    func testLockedKeychainIsNotAMissingItem() {
        // errSecSuccess = 0, errSecItemNotFound = -25300,
        // errSecInteractionNotAllowed = -25308 (locked Keychain, no UI).
        let locked = KeychainPrinterSecret.interpretKeychainRead(
            status: -25308,
            itemNotFound: -25300,
            success: 0,
            decoded: nil)
        XCTAssertEqual(locked, .failure(.unavailable(status: -25308)))

        let missing = KeychainPrinterSecret.interpretKeychainRead(
            status: -25300,
            itemNotFound: -25300,
            success: 0,
            decoded: nil)
        XCTAssertEqual(missing, .success(.missing))

        let garbage = KeychainPrinterSecret.interpretKeychainRead(
            status: 0,
            itemNotFound: -25300,
            success: 0,
            decoded: nil)
        XCTAssertEqual(garbage, .failure(.undecodable))

        let found = KeychainPrinterSecret.interpretKeychainRead(
            status: 0,
            itemNotFound: -25300,
            success: 0,
            decoded: .legacyAccessCode("AB12CD34"))
        XCTAssertEqual(found, .success(.found(.legacyAccessCode("AB12CD34"))))
    }

    func testUnreadableKeychainMustNotBeWrittenBack() {
        var enabled = AutoDrySettings()
        enabled.enabled = true
        enabled.runDuringPrint = true
        let record = KeychainPrinterRecord(accessCode: "AB12CD34", defaultSettings: enabled)

        let readable = KeychainPrinterSecret.launchHeaterState(
            lookup: .success(.found(.record(record))))
        XCTAssertTrue(readable.mayPersist)
        XCTAssertTrue(readable.policy.defaultSettings.enabled)
        XCTAssertTrue(readable.policy.defaultSettings.runDuringPrint)

        let locked = KeychainPrinterSecret.launchHeaterState(
            lookup: .failure(.unavailable(status: -25308)))
        XCTAssertFalse(locked.mayPersist)
        XCTAssertFalse(locked.policy.defaultSettings.enabled)
        XCTAssertFalse(locked.policy.defaultSettings.runDuringPrint)

        let missing = KeychainPrinterSecret.launchHeaterState(lookup: .success(.missing))
        XCTAssertTrue(missing.mayPersist)
        XCTAssertFalse(missing.policy.defaultSettings.enabled)
    }

    func testSessionHoldStaysOffWhenOrchestratorIsRebuilt() {
        var defaults = AutoDrySettings()
        defaults.enabled = true
        defaults.runDuringPrint = true
        defaults.highThreshold = 30
        var persisted = defaults
        persisted.highThreshold = 28
        let rebuilt = AutoDrySettings.withSessionHolds(
            persistedByAmsId: [128: persisted],
            defaultSettings: defaults,
            heldOffAmsIds: [0, 128])
        XCTAssertEqual(rebuilt[0]?.enabled, false)
        XCTAssertEqual(rebuilt[0]?.runDuringPrint, true)
        XCTAssertEqual(rebuilt[0]?.highThreshold, 30)
        XCTAssertEqual(rebuilt[128]?.enabled, false)
        XCTAssertEqual(rebuilt[128]?.highThreshold, 28)
        let untouched = AutoDrySettings.withSessionHolds(
            persistedByAmsId: [128: persisted],
            defaultSettings: defaults,
            heldOffAmsIds: [])
        XCTAssertEqual(untouched[128]?.enabled, true)
        XCTAssertNil(untouched[0])
    }

    func testEmptyAndWhitespacePayloadsAreRejected() {
        XCTAssertNil(KeychainPrinterSecret.decode(Data()))
        XCTAssertNil(KeychainPrinterSecret.decode(Data("   ".utf8)))
        XCTAssertNil(KeychainPrinterSecret.decode(Data("{".utf8)))
    }
}
