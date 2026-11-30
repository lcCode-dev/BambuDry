import Foundation
import SwiftUI
import BambuDryCore

@MainActor
final class AppModel: ObservableObject {

    enum Status: Equatable {
        case notConfigured
        case connecting
        case connected
        case disconnected(reason: String)
    }

    @Published var config: AppConfig
    @Published var status: Status = .notConfigured
    @Published var snapshots: [Int: AMSSnapshot] = [:]   // keyed by amsId
    @Published var lastDecisions: [Int: AutoDryController.Decision] = [:]
    @Published var publishLog: [String] = []             // last few sent commands
    @Published var dryRun: Bool = false                   // exposed in Settings; default LIVE
    /// Set when a heater-policy edit could not be written to the Keychain.
    /// The in-memory toggle stays on the last persisted value.
    @Published var settingsError: String?
    /// False when launch could not read the Keychain. The in-memory policy is
    /// a disabled fallback and must not be written over the stored record.
    private var policyMayPersist = true
    /// AMS units whose auto-dry disable failed to persist. Forced off on every
    /// orchestrator this process builds, including MQTT reconnects.
    private var sessionHeldOffAmsIds: Set<Int> = []

    private var transport: LANTransport?
    private var orchestrator: Orchestrator?
    private var runTask: Task<Void, Never>?

    init() {
        let loadedInfo = Storage.loadConfig()
        var loaded = loadedInfo?.config ?? .empty
        let mayPersist = loadedInfo?.mayPersist ?? true
        // Clamp again so a hand-edited record still matches the slider ranges.
        loaded.defaultSettings.sanitize()
        for (key, var s) in loaded.amsSettings {
            s.sanitize()
            loaded.amsSettings[key] = s
        }
        self.config = loaded
        self.policyMayPersist = mayPersist
        if mayPersist {
            // Persist the resolved config. For a legacy access-code item this
            // upgrades the Keychain record in place, with heater policy still off.
            try? Storage.saveConfig(loaded)
        } else {
            settingsError = "Keychain couldn’t be read. Heater settings were left unchanged."
        }

        if !config.serial.isEmpty,
           !config.lanIP.isEmpty,
           Storage.loadAccessCode(forSerial: config.serial) != nil {
            self.status = .connecting
            // Kick off the connection right now, on app launch — don't wait
            // for the user to click the menu bar icon. The dropdown's onAppear
            // only fires when the dropdown is opened.
            Task { @MainActor [weak self] in
                self?.start()
            }
        }
    }

    var isConfigured: Bool {
        !config.serial.isEmpty
            && !config.lanIP.isEmpty
            && Storage.loadAccessCode(forSerial: config.serial) != nil
    }

    /// Persist config + access code, then (re)connect.
    func saveAndConnect(_ updated: AppConfig, accessCode: String) {
        var updated = updated
        updated.defaultSettings.sanitize()
        for (key, var settings) in updated.amsSettings {
            settings.sanitize()
            updated.amsSettings[key] = settings
        }
        do {
            if !policyMayPersist {
                // The form was filled from the disabled fallback. Keep the
                // stored heater policy and only update identity plus the code.
                // Do not mark that fallback safe to persist until both writes
                // succeed and `config` holds the policy that was written.
                switch try Storage.storedCommandPolicy(forSerial: updated.serial) {
                case .missing:
                    break
                case .loaded(let policy):
                    updated.apply(policy)
                }
            }
            // The access code and the heater flags are one Keychain item.
            // Writing them together is what makes a later file rewrite unable
            // to enable drying without also knowing the access code.
            try Storage.saveRecord(KeychainPrinterRecord(
                accessCode: accessCode,
                defaultSettings: updated.defaultSettings,
                amsSettings: updated.amsSettings), forSerial: updated.serial)
            try Storage.saveConfig(updated)
            self.config = updated
            self.policyMayPersist = true
            releasePersistedOffHolds()
            refreshHoldWarning()
            stop()
            start()
        } catch {
            status = .disconnected(reason: "save failed: \(error.localizedDescription)")
        }
    }

    /// Replace settings for one AMS unit and persist.
    ///
    /// The Keychain write happens before the UI or the live controller sees
    /// the change. A failed write leaves the previous policy in place and
    /// surfaces `settingsError`, so a disable cannot look saved when it was not.
    @discardableResult
    func updateSettings(amsId: Int, _ block: (inout AutoDrySettings) -> Void) -> Bool {
        var updated = config
        var s = updated.settings(forAmsId: amsId)
        block(&s)
        updated.setSettings(s, forAmsId: amsId)
        let before = config
        guard commit(updated) else {
            if config != before {
                push(liveSettings(forAmsId: amsId), forAmsId: amsId)
            }
            return false
        }
        // A failed Stop leaves `enabled` true in config. A later slider save
        // still carries that flag; only an actual persisted off releases the
        // hold. Otherwise this session would start drying again.
        releasePersistedOffHolds()
        refreshHoldWarning()
        push(liveSettings(forAmsId: amsId), forAmsId: amsId)
        return true
    }

    /// Replace default settings (applied to AMS units without per-id overrides).
    func updateDefaultSettings(_ block: (inout AutoDrySettings) -> Void) {
        var updated = config
        block(&updated.defaultSettings)
        let before = config
        guard commit(updated) else {
            if config != before, let orch = orchestrator {
                let restored = config.defaultSettings
                Task { await orch.setDefaultSettings(restored) }
            }
            return
        }
        let settings = updated.defaultSettings
        if let orch = orchestrator {
            Task { await orch.setDefaultSettings(settings) }
        }
        releasePersistedOffHolds()
        refreshHoldWarning()
        for id in sessionHeldOffAmsIds {
            push(liveSettings(forAmsId: id), forAmsId: id)
        }
    }

    /// Persist heater policy, then publish it. Returns false without taking
    /// `updated` when the Keychain update fails. A launch that never read the
    /// Keychain reloads the stored policy instead of writing the fallback.
    private func commit(_ updated: AppConfig) -> Bool {
        if !policyMayPersist {
            do {
                switch try Storage.storedCommandPolicy(forSerial: config.serial) {
                case .missing:
                    policyMayPersist = true
                case .loaded(let policy):
                    var restored = config
                    restored.apply(policy)
                    config = restored
                    policyMayPersist = true
                    settingsError = "Keychain is available again. Saved heater settings were restored. Change them again to update."
                    return false
                }
            } catch {
                settingsError = error.localizedDescription
                return false
            }
        }
        do {
            try Storage.saveConfig(updated)
        } catch {
            settingsError = error.localizedDescription
            return false
        }
        config = updated
        return true
    }

    /// Drop holds whose auto-dry off state is now what the Keychain saved.
    private func releasePersistedOffHolds() {
        sessionHeldOffAmsIds = Set(sessionHeldOffAmsIds.filter { id in
            config.settings(forAmsId: id).enabled
        })
    }

    /// A successful save clears Keychain errors. It must not also hide that a
    /// failed Stop is still holding the heater off for this session.
    private func refreshHoldWarning() {
        if sessionHeldOffAmsIds.isEmpty {
            settingsError = nil
        } else {
            settingsError = "Auto-dry is stopped for this session and will resume next launch."
        }
    }

    /// Persisted per-AMS settings, with session holds applied. A reconnect
    /// builds a new orchestrator from this map, so a Stop that did not persist
    /// cannot come back on as soon as the broker drops.
    private func orchestratorSettingsByAmsId() -> [Int: AutoDrySettings] {
        let persisted = Dictionary(uniqueKeysWithValues:
            config.amsSettings.compactMap { kv -> (Int, AutoDrySettings)? in
                guard let id = Int(kv.key) else { return nil }
                return (id, kv.value)
            })
        return AutoDrySettings.withSessionHolds(
            persistedByAmsId: persisted,
            defaultSettings: config.defaultSettings,
            heldOffAmsIds: sessionHeldOffAmsIds)
    }

    private func push(_ settings: AutoDrySettings, forAmsId amsId: Int) {
        guard let orch = orchestrator else { return }
        Task { await orch.setSettings(settings, forAmsId: amsId) }
    }

    func setDryRun(_ dryRun: Bool) {
        self.dryRun = dryRun
        if let orch = orchestrator {
            Task { await orch.setDryRun(dryRun) }
        }
    }

    /// Immediately publish a STOP for the given AMS, bypassing the controller
    /// and anti-cycling gates. Also disables auto-dry for that AMS so the
    /// controller doesn't re-fire a START on the next tick when humidity is
    /// still above threshold. User intent: "stop it and stop managing it."
    func stopDryingNow(amsId: Int) {
        guard let transport = transport else { return }
        var updated = config
        var disabled = updated.settings(forAmsId: amsId)
        disabled.enabled = false
        updated.setSettings(disabled, forAmsId: amsId)
        let saved = commit(updated)
        // The hold is recorded before any reconnect can rebuild the orchestrator
        // from `config`, which still has auto-dry on when the save failed.
        if saved {
            sessionHeldOffAmsIds.remove(amsId)
            refreshHoldWarning()
        } else {
            sessionHeldOffAmsIds.insert(amsId)
            let why = settingsError ?? "Heater settings were not saved."
            settingsError = why + " Auto-dry is stopped for this session and will resume next launch."
        }
        push(liveSettings(forAmsId: amsId), forAmsId: amsId)
        do {
            let json = try transport.stopDrying(amsId: amsId)
            publishLog.append("[\(timestamp())] manual stop ams=\(amsId) → \(json)")
            publishLog = Array(publishLog.suffix(20))
        } catch {
            publishLog.append("[\(timestamp())] manual stop FAILED ams=\(amsId): \(error)")
        }
    }

    /// Settings the live controller should use. A session hold forces auto-dry
    /// off even when `config` still has it on because the Keychain write failed.
    private func liveSettings(forAmsId id: Int) -> AutoDrySettings {
        var settings = config.settings(forAmsId: id)
        if sessionHeldOffAmsIds.contains(id) {
            settings.enabled = false
        }
        return settings
    }

    /// Immediately publish a START for the given AMS, bypassing anti-cycling.
    /// Useful for "test now" buttons.
    func startDryingNow(amsId: Int, filament: String, tempC: Int, hours: Int) {
        guard let transport = transport else { return }
        do {
            let json = try transport.startDrying(amsId: amsId,
                                                 filament: filament,
                                                 tempC: tempC,
                                                 hours: hours)
            publishLog.append("[\(timestamp())] manual start ams=\(amsId) → \(json)")
            publishLog = Array(publishLog.suffix(20))
        } catch {
            publishLog.append("[\(timestamp())] manual start FAILED ams=\(amsId): \(error)")
        }
    }

    func start() {
        guard isConfigured else { return }
        runTask?.cancel()
        runTask = Task { [weak self] in
            await self?.runConnectionLoop()
        }
    }

    /// Connection loop with exponential-backoff retries. Bambu's printer broker
    /// will sometimes drop the first connect after fresh credentials are
    /// entered (broker hasn't fully released a prior session, transient TLS
    /// stutter, etc). We rebuild a fresh transport + orchestrator on each
    /// retry rather than trusting CocoaMQTT's internal autoReconnect, since
    /// that doesn't propagate failures back through our async run() call.
    private func runConnectionLoop() async {
        let backoffSeconds = [2, 5, 10, 20, 30, 60]
        var attempt = 0

        while !Task.isCancelled {
            guard let code = Storage.loadAccessCode(forSerial: config.serial) else { return }

            let transport = LANTransport(config: .init(
                host: config.lanIP,
                serial: config.serial,
                accessCode: code))
            let orch = Orchestrator(transport: transport, config: .init(
                settingsByAmsId: orchestratorSettingsByAmsId(),
                defaultSettings: config.defaultSettings,
                dryRun: dryRun))

            await MainActor.run {
                self.transport = transport
                self.orchestrator = orch
                self.status = .connecting
            }

            let eventTask = Task { [weak self] in
                guard let self else { return }
                for await event in await orch.events() {
                    await self.handle(event)
                }
            }

            do {
                try await orch.run()
                // Clean stream end (rare — usually means we're shutting down).
                eventTask.cancel()
                return
            } catch {
                eventTask.cancel()
                if Task.isCancelled { return }

                attempt += 1
                let delay = backoffSeconds[min(attempt - 1, backoffSeconds.count - 1)]
                await MainActor.run {
                    self.status = .disconnected(reason: "\(error) — retry in \(delay)s")
                }
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            }
        }
    }

    func stop() {
        runTask?.cancel()
        runTask = nil
        transport?.disconnect()
        transport = nil
        orchestrator = nil
        snapshots.removeAll()
        lastDecisions.removeAll()
    }

    private func handle(_ event: Orchestrator.Event) async {
        await MainActor.run {
            switch event.kind {
            case .observed(let snap):
                self.snapshots[snap.amsId] = snap
                if self.status != .connected { self.status = .connected }
            case .decision(let id, let d):
                self.lastDecisions[id] = d
            case .sent(let id, let json):
                self.publishLog.append("[\(self.timestamp())] ams=\(id) → \(json)")
                self.publishLog = Array(self.publishLog.suffix(20))
            case .dryRunSkipped(let id, _):
                self.publishLog.append("[\(self.timestamp())] dry-run ams=\(id)")
                self.publishLog = Array(self.publishLog.suffix(20))
            case .error(let msg):
                self.status = .disconnected(reason: msg)
            }
        }
    }

    private func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }

    var sortedSnapshots: [AMSSnapshot] {
        snapshots.values.sorted { $0.amsId < $1.amsId }
    }

    /// Aggregate state for the menu bar icon.
    var menuBarState: MenuBarState {
        let snaps = snapshots.values
        if snaps.contains(where: { $0.isCurrentlyDrying }) { return .drying }
        if snaps.contains(where: { snap in
            let s = config.settings(forAmsId: snap.amsId)
            guard s.enabled, let rh = snap.humidityPercent else { return false }
            return rh >= s.highThreshold
        }) { return .humidAlert }
        if status == .connecting { return .connecting }
        if case .disconnected = status { return .offline }
        return .ok
    }
}

enum MenuBarState {
    case ok, drying, humidAlert, connecting, offline

    var systemImage: String {
        switch self {
        case .ok:          return "humidity"
        case .drying:      return "flame.fill"
        case .humidAlert:  return "humidity.fill"
        case .connecting:  return "ellipsis.circle"
        case .offline:     return "wifi.slash"
        }
    }
}
