import Foundation
import CocoaMQTT

/// CocoaMQTT-backed transport for a single Bambu printer over LAN.
///
/// Wire format (verified against firmware):
/// - Host: `<printer_ip>:8883`
/// - TLS. The printer cert is not publicly trusted, so the socket evaluates
///   trust manually. The leaf SPKI SHA-256 must match the pin saved for this
///   serial before MQTT CONNECT is sent. The app never pins a key by itself;
///   the user confirms it. A different key refuses the handshake, so the
///   LAN access code is not sent.
/// - MQTT v3.1.1, username "bblp", password = LAN access code
/// - Subscribe `device/<serial>/report`, publish `device/<serial>/request`
public final class LANTransport: @unchecked Sendable {

    public struct Config: Sendable {
        public let host: String
        public let port: UInt16
        public let serial: String
        public let accessCode: String
        public let clientID: String
        public init(host: String,
                    port: UInt16 = 8883,
                    serial: String,
                    accessCode: String,
                    clientID: String = "bambudry-\(UUID().uuidString.prefix(8))") {
            self.host = host
            self.port = port
            self.serial = serial
            self.accessCode = accessCode
            self.clientID = clientID
        }
    }

    public enum TransportError: Error, CustomStringConvertible {
        case connectFailed(CocoaMQTTConnAck)
        case connectTimedOut
        case socketDisconnected(String)
        case notConnected
        case publishFailed
        case decodeFailed(Error)
        /// `presentedFingerprint` is empty when the peer certificate could not be read.
        /// `firstUse` is true when no pin is saved for this serial yet.
        case untrustedCertificate(presentedFingerprint: String, firstUse: Bool)
        case certificatePinUnavailable
        public var description: String {
            switch self {
            case .connectFailed(let ack): return "MQTT connect failed: \(ack)"
            case .connectTimedOut:        return "MQTT connect timed out"
            case .socketDisconnected(let s): return "Socket disconnected during connect: \(s)"
            case .notConnected:           return "MQTT not connected"
            case .publishFailed:          return "MQTT publish failed"
            case .decodeFailed(let err):  return "Report decode failed: \(err)"
            case .untrustedCertificate(let presented, let firstUse):
                if presented.isEmpty {
                    return "Printer TLS certificate could not be read; refusing to send the access code"
                }
                if firstUse {
                    return "Printer TLS certificate \(presented) is not trusted yet; refusing to send the access code"
                }
                return "Printer TLS certificate \(presented) does not match the one previously trusted for this serial. Refusing to send the access code. Pass --trust-certificate \(presented) after confirming the printer was reset."
            case .certificatePinUnavailable:
                return "Could not use the saved printer certificate pin; refusing to send the access code"
            }
        }
    }

    public let config: Config

    /// Verbose logging hook. Set this to `print` for stdout debug output.
    public var debugLog: (@Sendable (String) -> Void)?

    private let mqtt: CocoaMQTT
    private let queue = DispatchQueue(label: "BambuDry.LANTransport", qos: .utility)
    private static let queueTokenKey = DispatchSpecificKey<UInt8>()
    private let bridge: MQTTBridge
    private let pinStore: any PrinterCertificatePinStore
    private let pinMode: PrinterCertificatePinMode
    private let stateLock = NSLock()
    /// Set on the socket thread when the handshake is refused. The initial
    /// connect consumes it. A refusal during auto-reconnect is left here and
    /// thrown once the report stream ends.
    private var trustFailure: TransportError?

    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var reportContinuation: AsyncStream<ReportEnvelope>.Continuation?
    private var connected: Bool = false

    private let decoder = JSONDecoder()

    /// Seed sequence_id from current Unix time so it stays monotonically
    /// increasing across app restarts. Some Bambu firmwares appear to dedupe
    /// commands based on (recent) sequence_id values — starting fresh from 1
    /// every launch could cause the printer to silently ignore commands that
    /// look like ones it just processed.
    private var sequenceID: Int = Int(Date().timeIntervalSince1970)
    private func nextSequenceID() -> String {
        queue.sync {
            defer { sequenceID &+= 1 }
            return String(sequenceID)
        }
    }

    /// `pinMode` defaults to requiring a user-confirmed pin. `.trustOnFirstUse`
    /// writes the first key into `pinStore`, which must not be the app store.
    public init(config: Config,
                pinStore: any PrinterCertificatePinStore = KeychainPrinterCertificatePinStore(),
                pinMode: PrinterCertificatePinMode = .requireConfirmedPin) {
        self.config = config
        self.pinStore = pinStore
        self.pinMode = pinMode
        self.mqtt = CocoaMQTT(clientID: config.clientID,
                              host: config.host,
                              port: config.port)
        self.bridge = MQTTBridge()

        mqtt.username = "bblp"
        mqtt.password = config.accessCode
        mqtt.keepAlive = 60
        mqtt.cleanSession = true
        mqtt.autoReconnect = true
        mqtt.autoReconnectTimeInterval = 5
        mqtt.enableSSL = true
        // This flag does not trust the peer. It asks CocoaMQTT to hand the
        // certificate to `mqtt(_:didReceive:completionHandler:)` instead of
        // applying the system CA store, which rejects printer certificates.
        // The callback accepts the handshake only when the leaf key matches
        // the saved pin.
        mqtt.allowUntrustCACertificate = true
        mqtt.delegate = bridge
        bridge.owner = self
        queue.setSpecific(key: Self.queueTokenKey, value: 1)
    }

    deinit {
        mqtt.autoReconnect = false
    }

    fileprivate func log(_ msg: String) { debugLog?("[LANTransport] \(msg)") }

    /// Connect and subscribe. Throws on bad creds, TLS failure, or timeout.
    public func connect(timeout: TimeInterval = 15) async throws {
        let connectTask: () async throws -> Void = {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.queue.async {
                    self.connectContinuation = cont
                    self.log("calling mqtt.connect(timeout: \(timeout))")
                    let ok = self.mqtt.connect(timeout: timeout)
                    self.log("mqtt.connect returned \(ok)")
                    if !ok {
                        self.connectContinuation = nil
                        cont.resume(throwing: TransportError.notConnected)
                    }
                }
            }
        }
        // Belt-and-suspenders timeout in case CocoaMQTT silently drops the
        // socket without firing didConnectAck or didDisconnect.
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await connectTask() }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeout + 5) * 1_000_000_000)
                    throw TransportError.connectTimedOut
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            if let failure = takeTrustFailure() {
                throw failure
            }
            throw error
        }
    }

    /// AsyncStream of decoded report envelopes. Call exactly once per transport.
    public func reportStream() -> AsyncStream<ReportEnvelope> {
        AsyncStream { continuation in
            // Install before returning so a trust refusal that arrives as soon
            // as the caller starts reading can finish this continuation.
            self.syncOnQueue {
                self.reportContinuation = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.queue.async { self?.reportContinuation = nil }
            }
        }
    }

    public func disconnect() {
        mqtt.disconnect()
    }

    // MARK: - Bridge callbacks (called from MQTTBridge on CocoaMQTT's queue)

    fileprivate func handleConnectAck(_ ack: CocoaMQTTConnAck) {
        queue.async {
            self.log("CONNACK \(ack)")
            let cont = self.connectContinuation
            self.connectContinuation = nil
            if ack == .accept {
                self.connected = true
                self.mqtt.subscribe("device/\(self.config.serial)/report")
                cont?.resume(returning: ())
            } else {
                cont?.resume(throwing: TransportError.connectFailed(ack))
            }
        }
    }

    func handleDisconnect(error: Error?) {
        queue.async {
            let msg = error?.localizedDescription ?? "no-error"
            self.log("DISCONNECT \(msg)")
            self.connected = false
            // If we're mid-connect, surface the disconnect as a failure.
            // A refused certificate wins over the generic socket error so the
            // access code is reported as withheld, not as a dropped socket.
            if let cont = self.connectContinuation {
                self.connectContinuation = nil
                cont.resume(throwing: self.takeTrustFailure()
                    ?? TransportError.socketDisconnected(msg))
                return
            }
            // Auto-reconnect refused the peer after CONNACK had already
            // cleared the connect continuation. End the report stream so
            // Orchestrator.run() can throw the trust error. Leave the failure
            // stored for that throw. An ordinary drop keeps the stream open
            // so CocoaMQTT can reconnect.
            guard self.hasTrustFailure() else { return }
            let continuation = self.reportContinuation
            self.reportContinuation = nil
            continuation?.finish()
        }
    }

    fileprivate func handleMessage(_ message: CocoaMQTTMessage) {
        let bytes = Data(message.payload)
        do {
            let envelope = try decoder.decode(ReportEnvelope.self, from: bytes)
            queue.async {
                self.reportContinuation?.yield(envelope)
            }
        } catch {
            log("decode failed: \(error)")
        }
    }

    // MARK: - Publish

    @discardableResult
    public func send(_ request: DryRequest) throws -> String {
        let data = try JSONEncoder().encode(request)
        guard let json = String(data: data, encoding: .utf8) else {
            throw TransportError.publishFailed
        }
        let topic = "device/\(config.serial)/request"
        let mid = mqtt.publish(topic, withString: json, qos: .qos1, retained: false)
        if mid < 0 { throw TransportError.publishFailed }
        return json
    }

    public func startDrying(amsId: Int, filament: String, tempC: Int, hours: Int) throws -> String {
        let req = DryRequest.start(amsId: amsId,
                                   filament: filament,
                                   tempC: tempC,
                                   hours: hours,
                                   sequenceId: nextSequenceID())
        return try send(req)
    }

    public func stopDrying(amsId: Int) throws -> String {
        let req = DryRequest.stop(amsId: amsId, sequenceId: nextSequenceID())
        return try send(req)
    }

    /// Ask the printer for a full status push. Necessary because regular updates
    /// are diff-only and frequently omit the AMS block.
    @discardableResult
    public func requestPushAll() throws -> String {
        let body = #"{"pushing":{"sequence_id":"0","command":"pushall"}}"#
        let topic = "device/\(config.serial)/request"
        let mid = mqtt.publish(topic, withString: body, qos: .qos1, retained: false)
        if mid < 0 { throw TransportError.publishFailed }
        return body
    }

    // MARK: - TLS pin

    /// Called from CocoaMQTT's trust callback, before CONNECT is written.
    func acceptPeerTrust(_ trust: SecTrust) -> Bool {
        let decision = PrinterTLSPin.evaluate(
            certificateDER: PrinterTLSPin.leafCertificateDER(in: trust),
            serial: config.serial,
            store: pinStore,
            mode: pinMode)
        switch decision {
        case .accept, .acceptAndPin:
            clearTrustFailure()
            log("TLS certificate accepted")
            return true
        case .needsConfirmation(let fingerprint):
            refuseTrust(.untrustedCertificate(presentedFingerprint: fingerprint, firstUse: true))
            return false
        case .rejectMismatch(let presented, _):
            refuseTrust(.untrustedCertificate(presentedFingerprint: presented, firstUse: false))
            return false
        case .rejectUnreadable:
            refuseTrust(.untrustedCertificate(presentedFingerprint: "", firstUse: false))
            return false
        case .rejectPinUnavailable:
            refuseTrust(.certificatePinUnavailable)
            return false
        }
    }

    private func refuseTrust(_ error: TransportError) {
        stateLock.lock()
        trustFailure = error
        stateLock.unlock()
        mqtt.autoReconnect = false
        log("TLS certificate rejected")
    }

    private func clearTrustFailure() {
        stateLock.lock()
        trustFailure = nil
        stateLock.unlock()
    }

    private func takeTrustFailure() -> TransportError? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let failure = trustFailure
        trustFailure = nil
        return failure
    }

    private func hasTrustFailure() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return trustFailure != nil
    }

    /// Throws a trust refusal that happened after the initial connect returned.
    func rethrowTrustFailure() throws {
        if let failure = takeTrustFailure() {
            throw failure
        }
    }

    /// Runs after work already queued on the transport queue.
    func waitForTransportQueue() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { cont.resume() }
        }
    }

    private func syncOnQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: Self.queueTokenKey) != nil {
            work()
        } else {
            queue.sync(execute: work)
        }
    }
}

// MARK: - MQTTBridge
//
// CocoaMQTT delivers the peer trust decision only through this delegate.
// Returning true is what allows MQTT CONNECT — and therefore the access
// code — to be written. An absent owner fails closed.

private final class MQTTBridge: NSObject, CocoaMQTTDelegate {
    weak var owner: LANTransport?

    func mqtt(_ mqtt: CocoaMQTT, didReceive trust: SecTrust, completionHandler: @escaping (Bool) -> Void) {
        let accept = owner?.acceptPeerTrust(trust) ?? false
        completionHandler(accept)
    }

    func mqtt(_ mqtt: CocoaMQTT, didConnectAck ack: CocoaMQTTConnAck) {
        owner?.handleConnectAck(ack)
    }

    func mqttDidDisconnect(_ mqtt: CocoaMQTT, withError err: Error?) {
        owner?.handleDisconnect(error: err)
    }

    func mqtt(_ mqtt: CocoaMQTT, didReceiveMessage message: CocoaMQTTMessage, id: UInt16) {
        owner?.handleMessage(message)
    }

    func mqtt(_ mqtt: CocoaMQTT, didPublishMessage message: CocoaMQTTMessage, id: UInt16) {}
    func mqtt(_ mqtt: CocoaMQTT, didPublishAck id: UInt16) {}
    func mqtt(_ mqtt: CocoaMQTT, didSubscribeTopics success: NSDictionary, failed: [String]) {
        if !failed.isEmpty {
            owner?.log("SUBSCRIBE failed for: \(failed)")
        } else {
            owner?.log("SUBSCRIBE ok: \(success)")
        }
    }
    func mqtt(_ mqtt: CocoaMQTT, didUnsubscribeTopics topics: [String]) {}
    func mqttDidPing(_ mqtt: CocoaMQTT) {}
    func mqttDidReceivePong(_ mqtt: CocoaMQTT) {}
}
