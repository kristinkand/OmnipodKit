//
//  OmniPumpManager+DeviceHandoff.swift
//  OmnipodKit
//
//  Handing the pod to another controller: LoopKit's PluginConfigurationSharing,
//  ExclusiveDeviceControl and PumpDeliveryOdometer. The kit keeps the contract's rules here:
//  an export carries no local state, live session or pending command; this controller's own
//  handle for the pod travels only in its `localState`, which the host saves and hands back at
//  the next adopt; an adopter owns the in-flight doses under the exporter's identities; a
//  controller that released drops its copies when it takes control back; and none books
//  delivery it did not command (PodState).
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import os.log

// MARK: - Configuration sharing

extension OmniPumpManager: PluginConfigurationSharing {

    /// Marks the pod shared: another controller may run it from this copy.
    public func exportConfiguration() -> SharedPluginConfiguration {
        if state.podState?.sharedWithAnotherController == false {
            podComms.markSharedWithAnotherController()
        }
        return state.sharedConfiguration(managerIdentifier: pluginIdentifier)
    }

    /// The state `init(adopting:localState:)` builds from, with this controller's own handle if
    /// `localState` holds one for the same pod; `takeControl()` searches if not.
    static func adoptedRawState(from configuration: SharedPluginConfiguration, localState: [String: Any]?) -> RawStateValue? {
        guard let shared = OmniPumpManagerState(rawValue: configuration.state) else {
            return nil
        }
        let handle = shared.podState.flatMap { OmniPumpManagerState.handle(in: localState, forPodAddress: $0.address) }
        return shared.adopted(handle: handle).rawValue
    }

    /// This controller's handle for its pod, from the manager's state.
    public var localState: [String: Any]? {
        state.localState
    }
}

extension OmniPumpManagerState {

    /// This controller's CoreBluetooth handle for the pod, with the pod's address so it is never
    /// used for another pod. Handles are per device, so the export never carries one.
    var localState: [String: Any]? {
        guard let pod = podState, let handle = pod.bleIdentifier else { return nil }
        return ["podAddress": pod.address, "bleIdentifier": handle]
    }

    /// The handle in `localState`, if it is for the pod at `address`.
    static func handle(in localState: [String: Any]?, forPodAddress address: UInt32) -> String? {
        guard let localState, localState["podAddress"] as? UInt32 == address else { return nil }
        return localState["bleIdentifier"] as? String
    }

    /// The export: facts about the pod, none of this controller's relationship to it.
    func sharedConfiguration(managerIdentifier: String) -> SharedPluginConfiguration {
        var shared = self
        // only the pod in use: the previous pod's history stays on the phone
        shared.previousPodState = nil
        shared.podConnectionReleased = false
        shared.refusesForeignSessionsSince = nil
        shared.configuredByAnotherController = false
        shared.inFlightDosesInheritedAway = false
        shared.rileyLinkConnectionManagerState = nil
        shared.updatePodStateFromPodComms(podState?.sharedFacts)
        let measured = shared.podState?.lastInsulinMeasurements
        // LoopKit's SharedPluginConfiguration has no delivered total: it goes in the state, under its own key,
        // for Trio's watch (the pod's total at the copy's time, to tell what the pod delivered since)
        var raw = shared.rawValue
        raw["deliveredUnits"] = measured?.delivered
        return SharedPluginConfiguration(managerIdentifier: managerIdentifier,
                                         asOf: measured?.validTime ?? Date(),
                                         state: raw)
    }

    /// Another controller's shared state as this one's: in-flight doses keep the exporter's
    /// identities, and delivery this controller did not command is not booked.
    func adopted(handle: String?) -> OmniPumpManagerState {
        var state = self
        // an export from before it left it out: the history is the phone's
        state.previousPodState = nil
        var pod = podState?.sharedFacts
        pod?.bleIdentifier = handle
        pod?.untrackedDeliveryIsForeign = true
        pod?.sharedWithAnotherController = true
        state.updatePodStateFromPodComms(pod)
        state.podConnectionReleased = false
        state.refusesForeignSessionsSince = nil
        state.configuredByAnotherController = true
        state.inFlightDosesInheritedAway = false
        state.rileyLinkConnectionManagerState = nil
        return state
    }

    /// Copies of a bolus or temp basal still in flight now belong to the controller taking over.
    mutating func releaseControl() {
        if !podConnectionReleased {
            refusesForeignSessionsSince = Date()
        }
        podConnectionReleased = true
        inFlightDosesInheritedAway = podState?.unfinalizedBolus != nil || podState?.unfinalizedTempBasal != nil
    }
}

extension PodState {

    /// The pod without this controller's handle, session keys, per-session counters or pending
    /// command. The EAP sequence and message number travel; the pod resynchronizes both.
    var sharedFacts: PodState {
        var pod = self
        pod.bleIdentifier = nil
        pod.unacknowledgedCommand = nil
        pod.lastDeliveryStatusReceived = nil
        pod.untrackedDeliveryIsForeign = false
        pod.bleMessageTransportState = BleMessageTransportState(ck: nil, noncePrefix: nil,
                                                                eapSeq: bleMessageTransportState.eapSeq,
                                                                messageNumber: bleMessageTransportState.messageNumber)
        return pod
    }

    /// Another controller ran the pod: forget the last delivery status, book no untracked delivery,
    /// and with `dropInFlight` drop the in-flight copies so the pod's status resolves them. A command
    /// still unconfirmed is dropped with nothing booked: the pod's status now answers for the other
    /// controller's commands, and the host's check of the pod's delivered total books any excess.
    mutating func resolveAfterForeignControl(dropInFlight: Bool) {
        lastDeliveryStatusReceived = nil
        untrackedDeliveryIsForeign = true
        unacknowledgedCommand = nil
        if dropInFlight {
            unfinalizedBolus = nil
            unfinalizedTempBasal = nil
        }
    }

    /// The pod's session counter was found ahead of this controller's. On a shared pod, another
    /// controller may have run it: resolve as after foreign control, keeping in-flight copies. A pod
    /// never shared resyncs as before: only this controller's own counter, saved late, can be
    /// behind. Returns whether another controller may have run the pod.
    mutating func resolveAfterSessionResync() -> Bool {
        guard sharedWithAnotherController else { return false }
        resolveAfterForeignControl(dropInFlight: false)
        return true
    }
}

extension PodComms {

    /// Drops this controller's handle for the pod; the manager's state follows through the delegate.
    func forgetHandle() {
        podStateLock.lock()
        podState?.bleIdentifier = nil
        podStateLock.unlock()
    }

    /// See PodState.sharedWithAnotherController. Once per pod; waits out a session in progress,
    /// like an insulin type change.
    func markSharedWithAnotherController() {
        podStateLock.lock()
        podState?.sharedWithAnotherController = true
        podStateLock.unlock()
    }
}

// MARK: - Exclusive control

extension OmniPumpManager: ExclusiveDeviceControl {

    /// LoopKit's SportMode report (#686): what this controller knows of the pod while it holds it. The facts are
    /// the export's, without this controller's keys, pairing or handle.
    public func exportStateReport() -> DeviceStateReport {
        let shared = state.sharedConfiguration(managerIdentifier: pluginIdentifier)
        return DeviceStateReport(managerIdentifier: shared.managerIdentifier, asOf: shared.asOf, state: shared.state)
    }

    /// Trio's watch mode brings the phone's manager up to date through its own hand-back (the watch's records and the
    /// pod read back on take), not through LoopKit's report, so nothing is taken on here. A host that sends reports
    /// would need this to take on the pod's facts while released.
    public func syncDeviceState(from report: DeviceStateReport) async {
        omnipodLogDeviceEvent("a device state report from \(report.managerIdentifier) of \(report.asOf) not taken on (Trio's hand-back reads the pod instead)")
    }

    public var isControlReleased: Bool {
        state.podConnectionReleased
    }

    /// Stops bidding for the pod's one BLE connection; pod state, pairing and keys are kept.
    /// Copies of a bolus or temp basal still in flight now belong to the controller taking over.
    public func releaseControl() {
        setState { $0.releaseControl() }
        (podComms as? BlePodComms)?.refusesForeignSessionsSince = state.refusesForeignSessionsSince
        (podComms as? BlePodComms)?.releaseConnection()

        // A saved handle that never connected is wrong: drop it from the pod state, so
        // `localState` goes nil and the next adopt searches.
        if let unproven = connectClock?.adoptedHandleThatNeverConnected() {
            podComms.forgetHandle()
            omnipodLogDeviceEvent("saved handle \(unproven) never connected — forgotten; the next adopt searches")
        }
    }

    /// Dials the pod before the host's next session, so connect and login overlap its other work. Not while
    /// released; a link already up or dialing is left alone.
    public func preconnect() {
        guard !state.podConnectionReleased, hasActivePod else { return }
        (podComms as? BlePodComms)?.preconnect()
    }

    /// Drops the link now instead of after the idle delay, for a host that sends nothing more. A queued or
    /// running session, or a held connection (foreground), keeps it.
    public func releaseLink() {
        (podComms as? BlePodComms)?.releaseIdleLink()
    }

    /// The pod's signal on the link that is up now, in dBm; nil without a link or before it was read. Trio's watch
    /// keeps a weak link for its next command instead of dialing again (4 December, 22:27: a link at -98 dBm was
    /// dropped for a fresh one, which then timed out).
    public var linkSignal: Int? {
        (podComms as? BlePodComms)?.linkSignal
    }

    /// For a host whose partner (Trio's watch) hasn't met this pod yet: while `letGo`, the link isn't held open
    /// between commands, not even in the foreground, and an idle link drops at once. A connected pod doesn't
    /// advertise, so the partner's search can't find it. Off again: the hold as for this pod before.
    public func setLetsPartnerMeetPod(_ letGo: Bool) {
        guard let blePodComms = podComms as? BlePodComms else { return }
        blePodComms.setHoldsConnectionBetweenCommands(!letGo && !state.configuredByAnotherController)
        if letGo { blePodComms.releaseIdleLink() }
    }

    /// Takes the pod back after a release, or starts the search an adopted manager needs.
    public func takeControl() {
        if state.podConnectionReleased {
            resumeControl()
            (podComms as? BlePodComms)?.rearmConnection()
        }
        if takeControlNeedsSearch, let address = state.podState?.address {
            (podComms as? BlePodComms)?.beginTakeoverSearch(podId: address)
        }
    }

    /// Lifts the release (see PodState.resolveAfterForeignControl).
    private func resumeControl() {
        connectClock?.beginAttempt(adoptedHandle: nil)
        (podComms as? BlePodComms)?.resolveAfterForeignControl(dropInFlight: state.inFlightDosesInheritedAway)
        setState { state in
            state.podConnectionReleased = false
            state.refusesForeignSessionsSince = nil
            state.inFlightDosesInheritedAway = false
        }
        (podComms as? BlePodComms)?.refusesForeignSessionsSince = nil
    }

    public var isControlReady: Bool {
        #if targetEnvironment(simulator)
        // The simulator has no radio, so no peripheral ever connects; any pod counts as ready.
        return state.podState != nil
        #else
        return peripheralStateDescription == "connected"
        #endif
    }

    /// Goes looking for the pod by address instead of waiting to hear it.
    @discardableResult
    public func escalateTakeControl() -> String? {
        guard let address = state.podState?.address, let ble = podComms as? BlePodComms else { return nil }
        if state.podConnectionReleased {
            resumeControl()
        }
        ble.escalateTakeover(podId: address)
        return String(format: "scan-adopt armed for pod 0x%X", address)
    }

    /// Ends the scan-adopt `escalateTakeControl()` armed: commands connect by this device's handle again.
    public func endTakeEscalation() {
        (podComms as? BlePodComms)?.endEscalation()
    }

    /// The BLE layer's connect clock; nil for a pod without one (Eros).
    var connectClock: ConnectClock? { (podComms as? BlePodComms)?.bluetoothManager?.connectClock }

    public func connectionDiagnostics() -> String? {
        guard let ble = (podComms as? BlePodComms)?.bluetoothManager else { return nil }
        return "\(ble.loanBleDiagnostics) pod=\(peripheralStateDescription) · \(ble.connectClock.summary(since: ble.connectClock.attemptStartedAt))"
    }

    /// The last EAP SQN resync: another controller established sessions since our last contact.
    public var lastForeignSessionAt: Date? {
        (podComms as? BlePodComms)?.lastSqnResync?.at
    }

    /// While set, every session that finds another controller's session after this date is refused.
    public var refusesForeignSessionsSince: Date? {
        get { state.refusesForeignSessionsSince }
        set {
            setState { $0.refusesForeignSessionsSince = newValue }
            (podComms as? BlePodComms)?.refusesForeignSessionsSince = newValue
        }
    }

    public var takeControlNeedsSearch: Bool {
        podComms is BlePodComms && state.podState != nil && state.podState?.bleIdentifier == nil
    }

    /// An adopter searches for a BLE pod unless `localState` holds this controller's handle for it.
    public static func takeControlNeedsSearch(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) -> Bool {
        guard let shared = OmniPumpManagerState(rawValue: configuration.state),
              shared.podType == dashType || shared.podType == omnipod5Type,
              let pod = shared.podState else { return false }
        return OmniPumpManagerState.handle(in: localState, forPodAddress: pod.address) == nil
    }

    /// The pod peripheral's CoreBluetooth state, for diagnostics.
    var peripheralStateDescription: String {
        guard let peripheral = (podComms as? BlePodComms)?.manager?.peripheral else {
            return "no-peripheral"
        }
        switch peripheral.state {
        case .disconnected:  return "disconnected"
        case .connecting:    return "connecting"
        case .connected:     return "connected"
        case .disconnecting: return "DISCONNECTING(wedged?)"
        @unknown default:    return "unknown(\(peripheral.state.rawValue))"
        }
    }
}

// MARK: - Delivered-total odometer

extension OmniPumpManager: PumpDeliveryOdometer {

    public var deliveredUnits: (units: Double, at: Date)? {
        guard let measured = state.podState?.lastInsulinMeasurements else { return nil }
        return (measured.delivered, measured.validTime)
    }

    public var deliveryPulseUnits: Double { Pod.pulseSize }

    public var bolusDeliveryRate: Double { Pod.bolusDeliveryRate }

    public var supportedTempBasalDurations: [TimeInterval] { Pod.supportedTempBasalDurations }

    public var untrackedBolusRemaining: Double { state.podState?.untrackedBolusRemaining ?? 0 }

    public var bolusUnderWayEndsAt: Date? { state.podState?.bolusUnderWayEndsAt }

    /// A real status read, bypassing the freshness shortcut in ensureCurrentPumpData.
    public func refreshDeliveredUnits() async -> Bool {
        await withCheckedContinuation { continuation in
            refreshDeliveredUnits { continuation.resume(returning: $0) }
        }
    }

    private func refreshDeliveredUnits(completion: @escaping (Bool) -> Void) {
        #if targetEnvironment(simulator)
        // No radio in the simulator: fake the round-trip and stamp a measurement, as jumpStartPod does.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self else { return completion(false) }
            self.setState { state in
                if state.podState?.lastInsulinMeasurements == nil {
                    var pod = state.podState
                    let delivered = pod?.setupUnitsDelivered ?? Pod.primeUnits
                    pod?.lastInsulinMeasurements = PodInsulinMeasurements(
                        insulinDelivered: delivered, reservoirLevel: nil, validTime: Date())
                    state.updatePodStateFromPodComms(pod)
                }
            }
            self.log.default("refreshDeliveredUnits simulated OK (no radio in the simulator)")
            completion(true)
        }
        #else
        getPodStatus(canOptimize: false) { result in
            if case .success(let status) = result, status != nil {
                completion(true)
            } else {
                completion(false)
            }
        }
        #endif
    }
}

// MARK: - Connect clock

/// CoreBluetooth's connect and disconnect edges, stamped as they happen, so a host polling on a
/// deferred timer can tell "connected late" from "looked late". Observation only. One per
/// `BluetoothManager`, so an adopt, release and re-adopt never reads another manager's attempt.
final class ConnectClock {
    private let lock = NSLock()
    private var _lastConnectAt: Date?
    private var _lastDisconnectAt: Date?
    private var _connectCount = 0
    private var _lastReason: String?
    private var _reasons: [String] = []
    /// Kept apart from `_lastReason`: a retry storm floods failures and would evict the one
    /// reason an established link died for.
    private var _lastDisconnectReason: String?
    private var _attemptStartedAt: Date?
    private var _adoptedHandle: String?

    /// When the current take began: at adopt, or at a take after a release.
    var attemptStartedAt: Date? { lock.lock(); defer { lock.unlock() }; return _attemptStartedAt }

    func beginAttempt(adoptedHandle: String?) {
        lock.lock()
        _lastConnectAt = nil; _lastDisconnectAt = nil; _connectCount = 0
        _lastReason = nil; _reasons = []; _lastDisconnectReason = nil
        _attemptStartedAt = Date()
        _adoptedHandle = adoptedHandle
        lock.unlock()
    }

    /// The handle this attempt's adopt attached from `localState`, if it never connected. Once per
    /// attempt; the caller drops it.
    func adoptedHandleThatNeverConnected() -> String? {
        lock.lock()
        let adopted = _adoptedHandle, connected = _connectCount > 0
        _adoptedHandle = nil
        lock.unlock()
        guard let adopted, !connected else { return nil }
        return adopted
    }

    /// CoreBluetooth's reason a link ended; nil means this process cancelled it.
    private func describe(_ error: Error?) -> String {
        guard let error = error else { return "reason=nil(local-cancel?)" }
        let ns = error as NSError
        return "reason=\(ns.domain)#\(ns.code)"
    }

    func noteConnect(appState: String) {
        lock.lock()
        _lastConnectAt = Date(); _connectCount += 1
        _reasons.append("+\(_connectCount)@\(appState)")
        if _reasons.count > 12 { _reasons.removeFirst() }
        lock.unlock()
    }

    func noteDisconnect(error: Error?, appState: String) {
        let d = describe(error)
        lock.lock()
        _lastDisconnectAt = Date(); _lastDisconnectReason = d
        _reasons.append("-\(d)@\(appState)")
        if _reasons.count > 12 { _reasons.removeFirst() }
        lock.unlock()
    }

    func noteFailToConnect(error: Error?, appState: String) {
        let d = describe(error)
        lock.lock()
        _lastReason = d
        _reasons.append("x\(d)@\(appState)")
        if _reasons.count > 12 { _reasons.removeFirst() }
        lock.unlock()
    }

    /// One field for a log line, relative to the attempt's start: the flap trail with each edge's
    /// reason and the app state it fired in.
    func summary(since start: Date?) -> String {
        lock.lock()
        let c = _lastConnectAt, d = _lastDisconnectAt, n = _connectCount
        let r = _lastReason, trail = _reasons, dr = _lastDisconnectReason
        lock.unlock()
        guard let start = start else { return "cb: (no anchor)" }
        func rel(_ t: Date?) -> String { t.map { String(format: "+%.1fs", $0.timeIntervalSince(start)) } ?? "never" }
        let why = r.map { " · lastFail=\($0)" } ?? ""
        let dwhy = dr.map { " · lastDrop=\($0)" } ?? ""
        let tr = trail.isEmpty ? "" : " · trail[\(trail.joined(separator: " "))]"
        return "cb: didConnect \(rel(c)) (n=\(n)) · didDisconnect \(rel(d))\(dwhy)\(why)\(tr)"
    }
}

/// The last EAP session counter the pod accepted from this controller, kept per pod on this device apart from
/// the pod state, and saved the moment the pod accepts it. The pod state with its own copy of the counter is
/// saved only when the host saves it, so after the app ends in between the saved copy is behind the pod's.
/// After AcceptedEapSqn by Jeremy Barnum and dnzxy (loopandlearn/OmnipodKit#177, 57fe873). Never part of the pod state
/// the host saves or exports: it is this controller's own record. One pod at a time: a new pod replaces it.
struct AcceptedEapSqn {
    private static let key = "OmnipodKit.acceptedEapSqn"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func podKey(_ pod: PodState) -> String {
        "\(pod.address)-\(pod.lotNo)-\(pod.lotSeq)"
    }

    func value(for pod: PodState) -> Int? {
        guard let saved = defaults.dictionary(forKey: Self.key), saved["pod"] as? String == Self.podKey(pod) else { return nil }
        return saved["sqn"] as? Int
    }

    func record(_ sqn: Int, for pod: PodState) {
        defaults.set(["pod": Self.podKey(pod), "sqn": sqn], forKey: Self.key)
    }
}
