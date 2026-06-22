//
//  BluetoothManager.swift
//  OmniBLE
//
//  Created by Randall Knutson on 10/10/21.
//  Copyright © 2021 LoopKit Authors. All rights reserved.
//

import CoreBluetooth
import Foundation
import LoopKit
import os.log

public enum BluetoothManagerError: Error {
    case bluetoothNotAvailable(CBManagerState)
}

extension BluetoothManagerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .bluetoothNotAvailable(let state):
            switch state {
            case .poweredOff:
                return LocalizedString("Bluetooth is powered off", comment: "Error description for BluetoothManagerError.bluetoothNotAvailable(.poweredOff)")
            case .resetting:
                return LocalizedString("Bluetooth is resetting", comment: "Error description for BluetoothManagerError.bluetoothNotAvailable(.resetting)")
            case .unauthorized:
                return LocalizedString("Bluetooth use is unauthorized", comment: "Error description for BluetoothManagerError.bluetoothNotAvailable(.unauthorized)")
            case .unsupported:
                return LocalizedString("Bluetooth use unsupported on this device", comment: "Error description for BluetoothManagerError.bluetoothNotAvailable(.unsupported)")
            case .unknown:
                return LocalizedString("Bluetooth is unavailable for an unknown reason.", comment: "Error description for BluetoothManagerError.bluetoothNotAvailable(.unknown)")
            default:
                return String(format: LocalizedString("Bluetooth is unavailable: %1$@", comment: "The format string for BluetoothManagerError.bluetoothNotAvailable for unknown state (1: the unknown state)"), String(describing: state))
            }
        }
    }
        
    public var recoverySuggestion: String? {
        switch self {
        case .bluetoothNotAvailable(let state):
            switch state {
            case .poweredOff:
                return LocalizedString("Turn bluetooth on", comment: "recoverySuggestion for BluetoothManagerError.bluetoothNotAvailable(.poweredOff)")
            case .resetting:
                return LocalizedString("Try again", comment: "recoverySuggestion for BluetoothManagerError.bluetoothNotAvailable(.resetting)")
            case .unauthorized:
                return LocalizedString("Please enable bluetooth permissions for this app in system settings", comment: "recoverySuggestion for BluetoothManagerError.bluetoothNotAvailable(.unauthorized)")
            case .unsupported:
                return LocalizedString("Please use a different device with bluetooth capabilities", comment: "recoverySuggestion for BluetoothManagerError.bluetoothNotAvailable(.unsupported)")
            default:
                return nil
            }
        }
    }
}

protocol OmniBLEConnectionDelegate: AnyObject {

    /**
     Tells the delegate that a peripheral has been connected to

     - parameter manager: The manager for the peripheral that was connected
     */
    func omnipodPeripheralDidConnect(manager: PeripheralManager)
    
    /**
     Tells the delegate that a connected peripheral has been restored from session restoration

     - parameter manager: The manager for the peripheral that was connected
     */
    func omnipodPeripheralWasRestored(manager: PeripheralManager)


    /**
     Tells the delegate that a peripheral was disconnected

     - parameter peripheral: The peripheral that was disconnected
     */
    func omnipodPeripheralDidDisconnect(peripheral: CBPeripheral, error: Error?)

    /**
     Tells the delegate that a peripheral failed to connect

     - parameter peripheral: The peripheral that failed to connect
     */
    func omnipodPeripheralDidFailToConnect(peripheral: CBPeripheral, error: Error?)

}

extension OmniBLEConnectionDelegate {
    /// V3: PodComms clears manager/session state before deep stack reset.
    func omnipodPeripheralPrepareForDeepReset(peripheralUUID: String) {}
}

protocol OmniBLERecoveryDelegate: AnyObject {
    /// V3: recovery escalation completed without establishing a pod session.
    func omnibleRecoveryEscalationWithoutSession(peripheralUUID: String, reason: String)
}


class BluetoothManager: NSObject {

    weak var connectionDelegate: OmniBLEConnectionDelegate?
    weak var recoveryDelegate: OmniBLERecoveryDelegate?

    private let log = OSLog(category: "BluetoothManager")

    /// Isolated to `managerQueue`
    private var manager: CBCentralManager! = nil
    
    /// Isolated to `managerQueue`
    private var devices: [OmniBLE] = []
    
    /// Isolated to `managerQueue`
    private var discoveryModeEnabled: Bool = false

    /// Isolated to `managerQueue`
    private var autoConnectIDs: Set<String> = [] {
        didSet {
            updateConnections()
        }
    }
    
    /// Isolated to `managerQueue`
    private var hasDiscoveredAllAutoConnectDevices: Bool {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        return autoConnectIDs.isSubset(of: devices.map { $0.manager.peripheral.identifier.uuidString })
    }

    /// Isolated to `managerQueue`
    private var expectingDeliberateCancel = false

    /// Isolated to `managerQueue`
    private var lastSilentReconnectAttemptByUUID: [String: Date] = [:]

    /// Isolated to `managerQueue` — V2 reconnect stabilization.
    private var lastConnectedAtByUUID: [String: Date] = [:]

    /// Isolated to `managerQueue` — V2 connect churn detection.
    private var connectChurnTimestampsByUUID: [String: [Date]] = [:]

    /// Isolated to `managerQueue` — V2 rate limit for user force-reconnect.
    private var lastForceReconnectAtByUUID: [String: Date] = [:]

    /// Isolated to `managerQueue` — V2 stuck `.connecting` detection.
    private var connectingSinceByUUID: [String: Date] = [:]

    /// Isolated to `managerQueue` — V2 missing `didDisconnect` after deliberate cancel.
    private var deliberateCancelPendingSinceByUUID: [String: Date] = [:]

    /// Isolated to `managerQueue` — V2 rate limit for BLE stack refresh escalations.
    private var lastEscalationAtByUUID: [String: Date] = [:]

    /// Isolated to `managerQueue` — V2/V3 post-connecting bootstrap settle deadline.
    private var bootstrapSettleUntilByUUID: [String: Date] = [:]

    /// Isolated to `managerQueue` — periodic stuck-connecting evaluation (V2/V3).
    private var stuckConnectingCheckTimer: DispatchSourceTimer?

    /// Isolated to `managerQueue` — V3 outage recovery mode diagnostics latch.
    private var outageRecoveryModeActiveLogged = false

    /// Minimum spacing between explicit connects triggered by silent-drop detection.
    private let silentReconnectMinInterval: TimeInterval = 15

    /// Isolated to `managerQueue`
    private lazy var reconnectWatchdog: ReconnectWatchdog = {
        let watchdog = ReconnectWatchdog(queue: managerQueue)
        watchdog.onCycleDue = { [weak self] peripheralUUID, cycleIndex, elapsed in
            self?.handleReconnectWatchdogCycle(peripheralUUID: peripheralUUID, cycleIndex: cycleIndex, elapsed: elapsed)
        }
        return watchdog
    }()

    // MARK: - Synchronization
    private let managerQueue = DispatchQueue(label: "com.OmniBLE.bluetoothManagerQueue", qos: .unspecified)

    override init() {
        super.init()

        managerQueue.sync {
            self.manager = CBCentralManager(delegate: self, queue: managerQueue, options: [CBCentralManagerOptionRestoreIdentifierKey: "com.OmniBLE"])
            _ = self.reconnectWatchdog
        }
    }

    func disarmReconnectWatchdog() {
        managerQueue.async {
            self.reconnectWatchdog.disarm()
            self.expectingDeliberateCancel = false
            self.deliberateCancelPendingSinceByUUID.removeAll()
            self.stuckConnectingCheckTimer?.cancel()
            self.stuckConnectingCheckTimer = nil
            self.syncOutageRecoveryModeDiagnostics(now: Date(), forceExit: true)
        }
    }
    
    @discardableResult
    private func addPeripheral(_ peripheral: CBPeripheral, podAdvertisement: PodAdvertisement?) -> OmniBLE {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        var device: OmniBLE! = devices.first(where: { $0.manager.peripheral.identifier == peripheral.identifier })

        if let device = device {
            log.default("Matched peripheral %{public}@ to existing device: %{public}@", peripheral, String(describing: device))
            device.manager.peripheral = peripheral
            if let podAdvertisement = podAdvertisement {
                device.advertisement = podAdvertisement
            }
        } else {
            device = OmniBLE(peripheralManager: PeripheralManager(peripheral: peripheral, configuration: .omnipod, centralManager: manager), advertisement: podAdvertisement)
            devices.append(device)
            log.info("Created device")
        }
        return device
    }
    
    // MARK: - Actions
    
    func discoverPods(completion: @escaping (BluetoothManagerError?) -> Void) {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        managerQueue.sync {
            self.discoverPods(completion)
        }
    }
    
    func endPodDiscovery() {
        managerQueue.sync {
            logBLE(event: "watchdog_disarm", fields: ["reason": "end_pod_discovery"])
            self.reconnectWatchdog.disarm()
            self.expectingDeliberateCancel = false
            self.discoveryModeEnabled = false
            self.manager.stopScan()
            
            // Disconnect from all devices not in our connection list
            for device in devices {
                let peripheral = device.manager.peripheral
                if !autoConnectIDs.contains(peripheral.identifier.uuidString) &&
                   (peripheral.state == .connected || peripheral.state == .connecting)
                {
                    log.default("Disconnecting from peripheral: %{public}@", peripheral)
                    manager.cancelPeripheralConnection(peripheral)
                }
            }
        }
    }
    
    func connectToDevice(uuidString: String) {
        managerQueue.async {
            self.autoConnectIDs.insert(uuidString)
        }
    }
    
    func disconnectFromDevice(uuidString: String) {
        managerQueue.async {
            if self.reconnectWatchdog.peripheralUUID == uuidString {
                self.logBLE(event: "watchdog_disarm", podUUID: uuidString, fields: ["reason": "deliberate_teardown"])
                self.reconnectWatchdog.disarm()
                self.expectingDeliberateCancel = false
            }
            self.clearStuckConnectingTracking(for: uuidString)
            self.autoConnectIDs.remove(uuidString)
        }
    }

    /// Snapshot for connection diagnostics (safe to call from any queue).
    func connectionDiagnosticsFields(forPeripheralUUID uuidString: String?) -> [String: Any] {
        managerQueue.sync {
            var fields: [String: Any] = ["cbState": manager.state.rawValue]
            if let uuidString {
                fields["isAutoconnect"] = autoConnectIDs.contains(uuidString)
            }
            return fields
        }
    }

    /// V2/V3: when stuck-connecting escalation last ran for this peripheral (any queue).
    func lastStuckConnectingEscalationAt(peripheralUUID: String) -> Date? {
        managerQueue.sync {
            lastEscalationAtByUUID[peripheralUUID]
        }
    }

    /// V3: remaining post-connecting settle delay before the first bootstrap fetch.
    func bootstrapSettleRemaining(peripheralUUID: String, now: Date = Date()) -> TimeInterval {
        managerQueue.sync {
            guard let settleUntil = bootstrapSettleUntilByUUID[peripheralUUID] else { return 0 }
            return max(0, settleUntil.timeIntervalSince(now))
        }
    }

    func consumeBootstrapSettle(peripheralUUID: String) {
        managerQueue.async {
            self.bootstrapSettleUntilByUUID.removeValue(forKey: peripheralUUID)
        }
    }

    /// V3: automatic link reset when post-connect bootstrap exhausts retries on a dead link.
    func escalateLinkAfterBootstrapExhaustion(peripheralUUID: String) {
        managerQueue.async {
            self.performBootstrapExhaustionLinkReset(peripheralUUID: peripheralUUID)
        }
    }

    /// V3: full in-process BLE stack reset when link reset fails to restore pod session.
    func performDeepStackReset(peripheralUUID: String, reason: String = "link_resets_without_session") {
        managerQueue.async {
            self.performDeepStackResetOnQueue(peripheralUUID: peripheralUUID, reason: reason)
        }
    }

    func isReconnectWatchdogArmed() -> Bool {
        managerQueue.sync {
            reconnectWatchdog.isArmed
        }
    }

    func isOutageRecoveryActive(now: Date = Date()) -> Bool {
        managerQueue.sync {
            isOutageRecoveryActiveOnQueue(now: now)
        }
    }

    /// Record a connecting episode for V3 bootstrap settle (also arms stuck-connecting tracking).
    func noteConnectingEpisode(peripheralUUID: String) {
        managerQueue.async {
            self.noteConnectingState(peripheralUUID: peripheralUUID)
        }
    }

    /// Called when comms detect the pod is not ready for a message session.
    func handleSilentPodNotConnected(peripheralUUID: String, sessionName: String, peripheralState: CBPeripheralState) {
        managerQueue.async {
            self.syncOutageRecoveryModeDiagnostics()
            switch peripheralState {
            case .disconnected:
                self.processSilentPodNotConnected(
                    peripheralUUID: peripheralUUID,
                    sessionName: sessionName,
                    peripheralState: peripheralState
                )
            case .connecting:
                self.processPodStuckConnecting(
                    peripheralUUID: peripheralUUID,
                    sessionName: sessionName
                )
            case .connected:
                self.processPhantomConnectedPodNotConnected(
                    peripheralUUID: peripheralUUID,
                    sessionName: sessionName
                )
            default:
                break
            }
        }
    }

    /// User-initiated reconnect; bypasses silent-drop debounce and resets a stuck link if needed.
    func forceReconnect(peripheralUUID: String, userInitiated: Bool = true) {
        managerQueue.async {
            self.performForceReconnect(peripheralUUID: peripheralUUID, userInitiated: userInitiated)
        }
    }

    private func processSilentPodNotConnected(
        peripheralUUID: String,
        sessionName: String,
        peripheralState: CBPeripheralState
    ) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        let isAutoconnect = autoConnectIDs.contains(peripheralUUID)
        guard ReconnectWatchdogPolicy.shouldRecoverFromSilentDrop(
            peripheralState: peripheralState.rawValue,
            sessionName: sessionName,
            isAutoconnect: isAutoconnect,
            discoveryModeEnabled: discoveryModeEnabled
        ) else {
            return
        }

        guard let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID }) else {
            return
        }

        let peripheral = device.manager.peripheral
        guard peripheral.state == .disconnected else {
            return
        }

        logBLE(
            event: "silent_disconnect_detected",
            podUUID: peripheralUUID,
            fields: [
                "sessionName": sessionName,
                "peripheralState": peripheral.state.rawValue
            ]
        )

        let now = Date()
        armReconnectWatchdogIfNeeded(peripheralUUID: peripheralUUID, source: "silent_disconnect")

        if let suppressionReason = stabilizationSuppressionReason(peripheralUUID: peripheralUUID, now: now) {
            logBLE(
                event: "reconnect_inhibited",
                podUUID: peripheralUUID,
                fields: ["source": "silent_disconnect", "reason": suppressionReason]
            )
            return
        }

        if usesConnectBootstrapHardeningV3(), reconnectWatchdog.isArmed {
            let lastExchange = Storage.shared.lastUpdateTime.value
            let lastSuccessfulExchange = lastExchange == .distantPast ? nil : lastExchange
            if ReconnectStabilizationPolicy.shouldBypassGraceAndCooldown(
                now: now,
                lastSuccessfulExchange: lastSuccessfulExchange,
                watchdogArmed: true
            ) {
                logBLE(
                    event: "outage_recovery_override",
                    podUUID: peripheralUUID,
                    fields: ["source": "silent_disconnect", "bypassed": "post_exchange_grace,post_connect_cooldown,connect_churn"]
                )
            }
        }

        if let lastAttempt = lastSilentReconnectAttemptByUUID[peripheralUUID],
           now.timeIntervalSince(lastAttempt) < silentReconnectMinInterval
        {
            return
        }

        guard canPerformReconnectCycle(for: peripheral) else {
            logBLE(
                event: "reconnect_inhibited",
                podUUID: peripheralUUID,
                fields: ["source": "silent_disconnect", "reason": "active_command_session"]
            )
            return
        }

        lastSilentReconnectAttemptByUUID[peripheralUUID] = now
        connectToPod(peripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
        logBLE(
            event: "reconnect_explicit",
            podUUID: peripheralUUID,
            fields: [
                "autoReconnectEnabled": autoReconnectEnabledForConnect(),
                "source": "silent_disconnect"
            ]
        )
    }

    private func processPhantomConnectedPodNotConnected(peripheralUUID: String, sessionName: String) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard usesConnectBootstrapHardeningV3(), isOutageRecoveryActiveOnQueue() else { return }

        let isAutoconnect = autoConnectIDs.contains(peripheralUUID)
        guard isAutoconnect, !discoveryModeEnabled, sessionName != "Deactivate pod" else { return }

        guard let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID }) else {
            return
        }

        let peripheral = device.manager.peripheral
        guard peripheral.state == .connected else { return }

        logBLE(
            event: "phantom_connected_pod_not_connected",
            podUUID: peripheralUUID,
            fields: [
                "sessionName": sessionName,
                "peripheralState": peripheral.state.rawValue
            ]
        )

        armReconnectWatchdogIfNeeded(peripheralUUID: peripheralUUID, source: "phantom_connected")

        guard canPerformReconnectCycle(for: peripheral) else {
            logBLE(
                event: "reconnect_inhibited",
                podUUID: peripheralUUID,
                fields: ["source": "phantom_connected", "reason": "active_command_session"]
            )
            return
        }

        performBootstrapExhaustionLinkReset(peripheralUUID: peripheralUUID, source: "phantom_connected")
    }

    private func processPodStuckConnecting(peripheralUUID: String, sessionName: String) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard usesReconnectStabilization() else { return }
        guard autoConnectIDs.contains(peripheralUUID) else { return }
        guard !discoveryModeEnabled else { return }
        guard sessionName != "Deactivate pod" else { return }

        guard let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID }) else {
            return
        }

        let peripheral = device.manager.peripheral
        guard peripheral.state == .connecting else { return }

        noteConnectingState(peripheralUUID: peripheralUUID)
        armReconnectWatchdogIfNeeded(peripheralUUID: peripheralUUID, source: "stuck_connecting")

        let now = Date()
        if let connectingSince = connectingSinceByUUID[peripheralUUID],
           StuckConnectingEscalationPolicy.shouldEscalateStuckConnecting(
               now: now,
               connectingSince: connectingSince,
               peripheralState: peripheral.state,
               lastEscalationAt: lastEscalationAtByUUID[peripheralUUID]
           ),
           canPerformReconnectCycle(for: peripheral)
        {
            performStuckConnectingEscalation(
                peripheralUUID: peripheralUUID,
                reason: "stuck_connecting",
                elapsedSec: now.timeIntervalSince(connectingSince)
            )
        }
    }

    private func performForceReconnect(peripheralUUID: String, userInitiated: Bool) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard autoConnectIDs.contains(peripheralUUID),
              let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID })
        else {
            logBLE(event: "force_reconnect_skipped", podUUID: peripheralUUID, fields: ["reason": "not_autoconnect"])
            return
        }

        let peripheral = device.manager.peripheral
        let now = Date()

        if !userInitiated,
           ReconnectStabilizationPolicy.shouldRateLimitForceReconnect(
               now: now,
               lastForceReconnectAt: lastForceReconnectAtByUUID[peripheralUUID],
               watchdogArmed: reconnectWatchdog.isArmed
           ),
           usesReconnectStabilization()
        {
            let stuckConnecting = peripheral.state == .connecting
                && connectingSinceByUUID[peripheralUUID].map {
                    now.timeIntervalSince($0) >= StuckConnectingEscalationPolicy.deliberateCancelTimeout
                } ?? false
            if !stuckConnecting {
                logBLE(
                    event: "force_reconnect_skipped",
                    podUUID: peripheralUUID,
                    fields: ["reason": "watchdog_active_rate_limit"]
                )
                return
            }
        }

        lastForceReconnectAtByUUID[peripheralUUID] = now
        lastSilentReconnectAttemptByUUID.removeValue(forKey: peripheralUUID)
        if userInitiated {
            clearStuckConnectingTracking(for: peripheralUUID)
            bootstrapSettleUntilByUUID.removeValue(forKey: peripheralUUID)
        }

        logBLE(
            event: "force_reconnect",
            podUUID: peripheralUUID,
            fields: [
                "peripheralState": peripheral.state.rawValue,
                "userInitiated": userInitiated
            ]
        )

        ConnectionDiagnosticsLogger.shared.startDisconnectSession(podUUID: peripheralUUID)

        if ReconnectWatchdogPolicy.shouldArmWatchdog(
            usesReconnectWatchdog: usesReconnectWatchdog(),
            isAutoconnect: true,
            expectingDeliberateCancel: false
        ), !reconnectWatchdog.isArmed {
            reconnectWatchdog.arm(peripheralUUID: peripheralUUID)
            logBLE(event: "watchdog_arm", podUUID: peripheralUUID, fields: ["source": "force_reconnect"])
        }

        switch peripheral.state {
        case .connected, .connecting:
            if usesReconnectStabilization(),
               peripheral.state == .connecting,
               let connectingSince = connectingSinceByUUID[peripheralUUID],
               now.timeIntervalSince(connectingSince) >= StuckConnectingEscalationPolicy.deliberateCancelTimeout,
               canPerformReconnectCycle(for: peripheral)
            {
                performStuckConnectingEscalation(
                    peripheralUUID: peripheralUUID,
                    reason: "force_reconnect",
                    elapsedSec: now.timeIntervalSince(connectingSince)
                )
                return
            }
            if usesReconnectWatchdog() {
                recordDeliberateCancelPending(peripheralUUID: peripheralUUID)
                expectingDeliberateCancel = true
            }
            manager.cancelPeripheralConnection(peripheral)
        case .disconnected:
            connectToPod(peripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
            logBLE(
                event: "reconnect_explicit",
                podUUID: peripheralUUID,
                fields: [
                    "autoReconnectEnabled": autoReconnectEnabledForConnect(),
                    "source": "force_reconnect"
                ]
            )
        default:
            connectToPod(peripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
            logBLE(
                event: "reconnect_explicit",
                podUUID: peripheralUUID,
                fields: [
                    "autoReconnectEnabled": autoReconnectEnabledForConnect(),
                    "source": "force_reconnect"
                ]
            )
        }
    }
    
    private func usesReconnectWatchdog() -> Bool {
        Storage.shared.podKeepAlive.value.usesReconnectWatchdog && !discoveryModeEnabled
    }

    private func usesReconnectStabilization() -> Bool {
        Storage.shared.podKeepAlive.value.usesReconnectStabilization && !discoveryModeEnabled
    }

    private func usesConnectBootstrapHardeningV3() -> Bool {
        Storage.shared.podKeepAlive.value.usesConnectBootstrapHardeningV3 && !discoveryModeEnabled
    }

    private func isOutageRecoveryActiveOnQueue(now: Date = Date()) -> Bool {
        guard usesConnectBootstrapHardeningV3(), reconnectWatchdog.isArmed else { return false }
        let lastExchange = Storage.shared.lastUpdateTime.value
        let lastSuccessfulExchange = lastExchange == .distantPast ? nil : lastExchange
        return OutageRecoveryMode.isActive(
            now: now,
            lastSuccessfulExchange: lastSuccessfulExchange,
            watchdogArmed: true
        )
    }

    private func syncOutageRecoveryModeDiagnostics(now: Date = Date(), forceExit: Bool = false) {
        guard usesConnectBootstrapHardeningV3() else { return }

        let active = !forceExit && isOutageRecoveryActiveOnQueue(now: now)
        let podUUID = reconnectWatchdog.peripheralUUID

        if active, !outageRecoveryModeActiveLogged {
            outageRecoveryModeActiveLogged = true
            let lastExchange = Storage.shared.lastUpdateTime.value
            let exchangeAgeSec = lastExchange == .distantPast
                ? -1
                : now.timeIntervalSince(lastExchange)
            logBLE(
                event: "outage_recovery_mode_entered",
                podUUID: podUUID,
                fields: ["exchangeAgeSec": exchangeAgeSec]
            )
        } else if !active, outageRecoveryModeActiveLogged {
            outageRecoveryModeActiveLogged = false
            logBLE(event: "outage_recovery_mode_exited", podUUID: podUUID)
        }
    }

    private func stabilizationSuppressionReason(peripheralUUID: String, now: Date = Date()) -> String? {
        guard usesReconnectStabilization() else { return nil }

        let lastExchange = Storage.shared.lastUpdateTime.value
        let lastSuccessfulExchange = lastExchange == .distantPast ? nil : lastExchange
        let connectedEventsInChurnWindow = recentConnectCount(for: peripheralUUID, now: now)

        var bypassGraceAndCooldown = false
        if usesConnectBootstrapHardeningV3(), reconnectWatchdog.isArmed {
            bypassGraceAndCooldown = ReconnectStabilizationPolicy.shouldBypassGraceAndCooldown(
                now: now,
                lastSuccessfulExchange: lastSuccessfulExchange,
                watchdogArmed: true
            )
        }

        return ReconnectStabilizationPolicy.suppressionReason(
            now: now,
            lastSuccessfulExchange: lastSuccessfulExchange,
            lastConnectedAt: lastConnectedAtByUUID[peripheralUUID],
            connectedEventsInChurnWindow: connectedEventsInChurnWindow,
            bypassGraceAndCooldown: bypassGraceAndCooldown
        )
    }

    private func clearAllTrackingForPeripheral(_ peripheralUUID: String) {
        lastSilentReconnectAttemptByUUID.removeValue(forKey: peripheralUUID)
        lastConnectedAtByUUID.removeValue(forKey: peripheralUUID)
        connectChurnTimestampsByUUID.removeValue(forKey: peripheralUUID)
        lastForceReconnectAtByUUID.removeValue(forKey: peripheralUUID)
        connectingSinceByUUID.removeValue(forKey: peripheralUUID)
        deliberateCancelPendingSinceByUUID.removeValue(forKey: peripheralUUID)
        lastEscalationAtByUUID.removeValue(forKey: peripheralUUID)
        bootstrapSettleUntilByUUID.removeValue(forKey: peripheralUUID)
        clearStuckConnectingTracking(for: peripheralUUID)
    }

    private func recordPeripheralConnect(peripheralUUID: String, now: Date = Date()) {
        lastConnectedAtByUUID[peripheralUUID] = now

        let cutoff = now.addingTimeInterval(-ReconnectStabilizationPolicy.churnWindow)
        var timestamps = connectChurnTimestampsByUUID[peripheralUUID] ?? []
        timestamps.append(now)
        connectChurnTimestampsByUUID[peripheralUUID] = timestamps.filter { $0 >= cutoff }
    }

    private func recentConnectCount(for peripheralUUID: String, now: Date) -> Int {
        let cutoff = now.addingTimeInterval(-ReconnectStabilizationPolicy.churnWindow)
        return (connectChurnTimestampsByUUID[peripheralUUID] ?? []).filter { $0 >= cutoff }.count
    }

    private func autoReconnectEnabledForConnect() -> Bool {
        if #available(iOS 17.0, *) {
            return !discoveryModeEnabled && Storage.shared.podKeepAlive.value.usesSystemAutoReconnect
        }
        return false
    }

    private func logBLE(event: String, podUUID: String? = nil, fields: [String: Any] = [:]) {
        ConnectionDiagnosticsLogger.shared.log(layer: "omnible_ble", event: event, podUUID: podUUID, fields: fields)
    }

    private func armReconnectWatchdogIfNeeded(peripheralUUID: String, source: String) {
        guard usesReconnectWatchdog(), !reconnectWatchdog.isArmed else { return }
        ConnectionDiagnosticsLogger.shared.startDisconnectSession(podUUID: peripheralUUID)
        reconnectWatchdog.arm(peripheralUUID: peripheralUUID)
        logBLE(event: "watchdog_arm", podUUID: peripheralUUID, fields: ["source": source])
        syncOutageRecoveryModeDiagnostics()
    }

    private func noteConnectingState(peripheralUUID: String, now: Date = Date()) {
        if connectingSinceByUUID[peripheralUUID] == nil {
            connectingSinceByUUID[peripheralUUID] = now
        }
        scheduleStuckConnectingCheck()
    }

    private func recordDeliberateCancelPending(peripheralUUID: String, now: Date = Date()) {
        deliberateCancelPendingSinceByUUID[peripheralUUID] = now
        noteConnectingState(peripheralUUID: peripheralUUID, now: now)
    }

    private func clearStuckConnectingTracking(for peripheralUUID: String) {
        connectingSinceByUUID.removeValue(forKey: peripheralUUID)
        deliberateCancelPendingSinceByUUID.removeValue(forKey: peripheralUUID)
        if connectingSinceByUUID.isEmpty && deliberateCancelPendingSinceByUUID.isEmpty {
            stuckConnectingCheckTimer?.cancel()
            stuckConnectingCheckTimer = nil
        }
    }

    private func scheduleStuckConnectingCheck() {
        guard usesReconnectStabilization() else { return }
        guard !connectingSinceByUUID.isEmpty || !deliberateCancelPendingSinceByUUID.isEmpty else { return }

        stuckConnectingCheckTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(flags: [], queue: managerQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            self?.evaluateStuckConnectingStates()
        }
        timer.resume()
        stuckConnectingCheckTimer = timer
    }

    private func evaluateStuckConnectingStates() {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard usesReconnectStabilization() else {
            stuckConnectingCheckTimer?.cancel()
            stuckConnectingCheckTimer = nil
            return
        }

        let now = Date()
        let outageRecoveryActive = isOutageRecoveryActiveOnQueue(now: now)

        for (peripheralUUID, cancelSince) in deliberateCancelPendingSinceByUUID {
            guard let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID }) else {
                deliberateCancelPendingSinceByUUID.removeValue(forKey: peripheralUUID)
                continue
            }

            let peripheral = device.manager.peripheral
            if StuckConnectingEscalationPolicy.shouldEscalateDeliberateCancelTimeout(
                now: now,
                deliberateCancelSince: cancelSince,
                peripheralState: peripheral.state,
                expectingDeliberateCancel: expectingDeliberateCancel,
                lastEscalationAt: lastEscalationAtByUUID[peripheralUUID]
            ), canPerformReconnectCycle(for: peripheral) {
                performStuckConnectingEscalation(
                    peripheralUUID: peripheralUUID,
                    reason: "deliberate_cancel_timeout",
                    elapsedSec: now.timeIntervalSince(cancelSince)
                )
                continue
            }

            if peripheral.state == .disconnected {
                deliberateCancelPendingSinceByUUID.removeValue(forKey: peripheralUUID)
            }
        }

        for (peripheralUUID, connectingSince) in connectingSinceByUUID {
            guard let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID }) else {
                connectingSinceByUUID.removeValue(forKey: peripheralUUID)
                continue
            }

            let peripheral = device.manager.peripheral
            if peripheral.state != .connecting {
                connectingSinceByUUID.removeValue(forKey: peripheralUUID)
                continue
            }

            if StuckConnectingEscalationPolicy.shouldEscalateStuckConnecting(
                now: now,
                connectingSince: connectingSince,
                peripheralState: peripheral.state,
                lastEscalationAt: lastEscalationAtByUUID[peripheralUUID],
                outageRecoveryActive: outageRecoveryActive
            ), canPerformReconnectCycle(for: peripheral) {
                performStuckConnectingEscalation(
                    peripheralUUID: peripheralUUID,
                    reason: "stuck_connecting",
                    elapsedSec: now.timeIntervalSince(connectingSince)
                )
            }
        }

        if connectingSinceByUUID.isEmpty && deliberateCancelPendingSinceByUUID.isEmpty {
            stuckConnectingCheckTimer?.cancel()
            stuckConnectingCheckTimer = nil
        }
    }

    private func performStuckConnectingEscalation(
        peripheralUUID: String,
        reason: String,
        elapsedSec: TimeInterval
    ) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard usesReconnectStabilization(),
              autoConnectIDs.contains(peripheralUUID),
              let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID })
        else {
            return
        }

        let now = Date()
        lastEscalationAtByUUID[peripheralUUID] = now
        expectingDeliberateCancel = false
        deliberateCancelPendingSinceByUUID.removeValue(forKey: peripheralUUID)
        connectingSinceByUUID.removeValue(forKey: peripheralUUID)
        lastSilentReconnectAttemptByUUID.removeValue(forKey: peripheralUUID)

        let peripheral = device.manager.peripheral
        let identifier = peripheral.identifier

        log.default(
            "Stuck connecting escalation (%{public}@, %{public}f s) for %{public}@",
            reason,
            elapsedSec,
            peripheralUUID
        )
        logBLE(
            event: "stuck_connecting_escalation",
            podUUID: peripheralUUID,
            fields: [
                "reason": reason,
                "elapsedSec": elapsedSec,
                "peripheralState": peripheral.state.rawValue
            ]
        )

        ConnectionDiagnosticsLogger.shared.startDisconnectSession(podUUID: peripheralUUID)

        if peripheral.state == .connected || peripheral.state == .connecting {
            manager.cancelPeripheralConnection(peripheral)
        }

        if let freshPeripheral = manager.retrievePeripherals(withIdentifiers: [identifier]).first {
            device.manager.peripheral = freshPeripheral
            logBLE(
                event: "peripheral_refreshed",
                podUUID: peripheralUUID,
                fields: ["peripheralState": freshPeripheral.state.rawValue]
            )
        }

        armReconnectWatchdogIfNeeded(peripheralUUID: peripheralUUID, source: "stuck_connecting_escalation")

        let targetPeripheral = device.manager.peripheral
        connectToPod(targetPeripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
        logBLE(
            event: "reconnect_explicit",
            podUUID: peripheralUUID,
            fields: [
                "autoReconnectEnabled": autoReconnectEnabledForConnect(),
                "source": "stuck_connecting_escalation",
                "escalationReason": reason
            ]
        )

        noteConnectingState(peripheralUUID: peripheralUUID, now: now)
        recoveryDelegate?.omnibleRecoveryEscalationWithoutSession(
            peripheralUUID: peripheralUUID,
            reason: "stuck_connecting_escalation"
        )
    }

    /// V3: cancel phantom `.connected` links and refresh the peripheral after bootstrap exhaustion.
    private func performBootstrapExhaustionLinkReset(peripheralUUID: String, source: String = "bootstrap_exhaustion") {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard usesConnectBootstrapHardeningV3(),
              autoConnectIDs.contains(peripheralUUID),
              let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID })
        else {
            return
        }

        let now = Date()
        lastEscalationAtByUUID[peripheralUUID] = now
        expectingDeliberateCancel = false
        deliberateCancelPendingSinceByUUID.removeValue(forKey: peripheralUUID)
        connectingSinceByUUID.removeValue(forKey: peripheralUUID)
        lastSilentReconnectAttemptByUUID.removeValue(forKey: peripheralUUID)
        bootstrapSettleUntilByUUID.removeValue(forKey: peripheralUUID)
        lastConnectedAtByUUID.removeValue(forKey: peripheralUUID)

        let peripheral = device.manager.peripheral
        let identifier = peripheral.identifier

        log.default("Bootstrap exhaustion link reset for %{public}@", peripheralUUID)
        logBLE(
            event: "bootstrap_link_reset",
            podUUID: peripheralUUID,
            fields: [
                "peripheralState": peripheral.state.rawValue,
                "source": source
            ]
        )

        ConnectionDiagnosticsLogger.shared.startDisconnectSession(podUUID: peripheralUUID)

        if peripheral.state == .connected || peripheral.state == .connecting {
            manager.cancelPeripheralConnection(peripheral)
        }

        if let freshPeripheral = manager.retrievePeripherals(withIdentifiers: [identifier]).first {
            device.manager.peripheral = freshPeripheral
            logBLE(
                event: "peripheral_refreshed",
                podUUID: peripheralUUID,
                fields: ["peripheralState": freshPeripheral.state.rawValue]
            )
        }

        armReconnectWatchdogIfNeeded(peripheralUUID: peripheralUUID, source: source)

        let targetPeripheral = device.manager.peripheral
        connectToPod(targetPeripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
        logBLE(
            event: "reconnect_explicit",
            podUUID: peripheralUUID,
            fields: [
                "autoReconnectEnabled": autoReconnectEnabledForConnect(),
                "source": source
            ]
        )

        noteConnectingState(peripheralUUID: peripheralUUID, now: now)
        recoveryDelegate?.omnibleRecoveryEscalationWithoutSession(
            peripheralUUID: peripheralUUID,
            reason: "bootstrap_link_reset"
        )
    }

    /// V3: coordinated deep teardown — clears tracking, comms state, and reconnects after settle.
    private func performDeepStackResetOnQueue(peripheralUUID: String, reason: String) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard usesConnectBootstrapHardeningV3(),
              autoConnectIDs.contains(peripheralUUID),
              let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID })
        else {
            return
        }

        guard canPerformReconnectCycle(for: device.manager.peripheral) else {
            logBLE(
                event: "deep_stack_reset_skipped",
                podUUID: peripheralUUID,
                fields: ["reason": "active_command_session"]
            )
            return
        }

        let peripheral = device.manager.peripheral
        let identifier = peripheral.identifier
        let peripheralState = peripheral.state.rawValue

        log.default("Deep stack reset (%{public}@) for %{public}@", reason, peripheralUUID)
        logBLE(
            event: "deep_stack_reset",
            podUUID: peripheralUUID,
            fields: [
                "reason": reason,
                "peripheralState": peripheralState,
                "clearedMaps": true
            ]
        )

        disarmReconnectWatchdog()
        expectingDeliberateCancel = false
        clearAllTrackingForPeripheral(peripheralUUID)

        connectionDelegate?.omnipodPeripheralPrepareForDeepReset(peripheralUUID: peripheralUUID)
        device.manager.resetForDeepStackRecovery()

        ConnectionDiagnosticsLogger.shared.startDisconnectSession(podUUID: peripheralUUID)

        if peripheral.state == .connected || peripheral.state == .connecting {
            manager.cancelPeripheralConnection(peripheral)
        }

        let settleSec = DeepStackResetPolicy.postDeepResetSettleInterval
        managerQueue.asyncAfter(deadline: .now() + settleSec) { [weak self] in
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.managerQueue))

            guard self.autoConnectIDs.contains(peripheralUUID),
                  let device = self.devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID })
            else {
                return
            }

            if let freshPeripheral = self.manager.retrievePeripherals(withIdentifiers: [identifier]).first {
                device.manager.peripheral = freshPeripheral
                self.logBLE(
                    event: "peripheral_refreshed",
                    podUUID: peripheralUUID,
                    fields: ["peripheralState": freshPeripheral.state.rawValue, "source": "deep_stack_reset"]
                )
            }

            self.armReconnectWatchdogIfNeeded(peripheralUUID: peripheralUUID, source: "deep_stack_reset")

            let targetPeripheral = device.manager.peripheral
            self.connectToPod(targetPeripheral, allowSystemAutoReconnect: !self.discoveryModeEnabled)
            self.logBLE(
                event: "reconnect_explicit",
                podUUID: peripheralUUID,
                fields: [
                    "autoReconnectEnabled": self.autoReconnectEnabledForConnect(),
                    "source": "deep_stack_reset",
                    "escalationReason": reason
                ]
            )

            self.noteConnectingState(peripheralUUID: peripheralUUID)
        }
    }

    private func canPerformReconnectCycle(for peripheral: CBPeripheral) -> Bool {
        if peripheral.state == .connected {
            return false
        }

        for device in devices where device.manager.peripheral.identifier == peripheral.identifier {
            if device.manager.hasActiveCommandSession {
                return false
            }
        }

        return true
    }

    private func handleReconnectWatchdogCycle(peripheralUUID: String, cycleIndex: Int, elapsed: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard usesReconnectWatchdog(),
              autoConnectIDs.contains(peripheralUUID),
              let device = devices.first(where: { $0.manager.peripheral.identifier.uuidString == peripheralUUID })
        else {
            reconnectWatchdog.disarm()
            return
        }

        let peripheral = device.manager.peripheral

        if peripheral.state == .connected {
            reconnectWatchdog.disarm()
            return
        }

        let now = Date()
        if let suppressionReason = stabilizationSuppressionReason(peripheralUUID: peripheralUUID, now: now) {
            log.debug("ReconnectWatchdog cycle %{public}d inhibited by stabilization; retrying later", cycleIndex)
            logBLE(
                event: "watchdog_cycle",
                podUUID: peripheralUUID,
                fields: [
                    "cycleIndex": cycleIndex,
                    "elapsedSec": elapsed,
                    "peripheralState": peripheral.state.rawValue,
                    "inhibited": true,
                    "inhibitReason": suppressionReason
                ]
            )
            reconnectWatchdog.recordCycleCompleted()
            return
        }

        guard canPerformReconnectCycle(for: peripheral) else {
            log.debug("ReconnectWatchdog cycle %{public}d inhibited; retrying later", cycleIndex)
            logBLE(
                event: "watchdog_cycle",
                podUUID: peripheralUUID,
                fields: [
                    "cycleIndex": cycleIndex,
                    "elapsedSec": elapsed,
                    "peripheralState": peripheral.state.rawValue,
                    "inhibited": true,
                    "inhibitReason": "active_command_session"
                ]
            )
            reconnectWatchdog.recordCycleCompleted()
            return
        }

        log.default(
            "ReconnectWatchdog cycle %{public}d (elapsed %{public}f s) for %{public}@",
            cycleIndex,
            elapsed,
            peripheralUUID
        )

        logBLE(
            event: "watchdog_cycle",
            podUUID: peripheralUUID,
            fields: [
                "cycleIndex": cycleIndex,
                "elapsedSec": elapsed,
                "peripheralState": peripheral.state.rawValue,
                "inhibited": false
            ]
        )

        manager.cancelPeripheralConnection(peripheral)

        if peripheral.state == .disconnected {
            connectToPod(peripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
            logBLE(
                event: "reconnect_explicit",
                podUUID: peripheralUUID,
                fields: ["autoReconnectEnabled": autoReconnectEnabledForConnect(), "source": "watchdog_cycle"]
            )
            reconnectWatchdog.recordCycleCompleted()
        } else {
            recordDeliberateCancelPending(peripheralUUID: peripheralUUID)
            expectingDeliberateCancel = true
            logBLE(event: "watchdog_deliberate_cancel", podUUID: peripheralUUID, fields: ["cycleIndex": cycleIndex])
        }
    }

    private func connectToPod(_ peripheral: CBPeripheral, allowSystemAutoReconnect: Bool) {
        if peripheral.state == .connecting, usesReconnectStabilization() {
            noteConnectingState(peripheralUUID: peripheral.identifier.uuidString)
        }

        var options: [String: Any]? = nil
        let autoReconnect = allowSystemAutoReconnect && autoReconnectEnabledForConnect()
        if autoReconnect,
           #available(iOS 17.0, *)
        {
            options = [CBConnectPeripheralOptionEnableAutoReconnect: true]
        }
        logBLE(
            event: "connect",
            podUUID: peripheral.identifier.uuidString,
            fields: [
                "autoReconnectEnabled": autoReconnect,
                "discoveryMode": discoveryModeEnabled,
                "peripheralState": peripheral.state.rawValue
            ]
        )
        manager.connect(peripheral, options: options)
    }

    private func updateConnections() {
        guard manager.state == .poweredOn else {
            log.debug("Skipping updateConnections until state is poweredOn")
            return
        }
        
        for device in devices {
            let peripheral = device.manager.peripheral
            if autoConnectIDs.contains(peripheral.identifier.uuidString) {
                if peripheral.state == .disconnected || peripheral.state == .disconnecting {
                    log.info("updateConnections: Connecting to peripheral: %{public}@", peripheral)
                    connectToPod(peripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
                }
            } else {
                if peripheral.state == .connected || peripheral.state == .connecting {
                    log.info("updateConnections: Disconnecting from peripheral: %{public}@", peripheral)
                    manager.cancelPeripheralConnection(peripheral)
                }
            }
        }
    }

    private func discoverPods(_ completion: @escaping (BluetoothManagerError?) -> Void) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        log.default("discoverPods()")
        

        guard manager.state == .poweredOn else {
            completion(.bluetoothNotAvailable(manager.state))
            return
        }

        // We will attempt to connect to all pairable devices when in discovery mode
        discoveryModeEnabled = true
        for device in devices {
            let peripheral = device.manager.peripheral
            if peripheral.state == .disconnected || peripheral.state == .disconnecting {
                log.info("discoverPods: Connecting to peripheral: %{public}@", peripheral)
                manager.connect(peripheral, options: nil)
            }
        }
        startScanning()

        completion(nil)
    }
    
    private func startScanning() {
        log.default("Start scanning")
        manager.scanForPeripherals(withServices: [OmnipodServiceUUID.advertisement.cbUUID], options: nil)
    }

    private func stopScanning() {
        log.default("Stop scanning")
        manager.stopScan()
    }

    // MARK: - Accessors
    
    public func getConnectedDevices() -> [OmniBLE] {
        var connected: [OmniBLE] = []
        managerQueue.sync {
            connected = self.devices.filter { $0.manager.peripheral.state == .connected }
        }
        return connected
    }

    override var debugDescription: String {
        
        var report = [
            "## BluetoothManager",
            "central: \(manager!)"
        ]

        for device in devices {
            report.append(String(reflecting: device))
            report.append("")
        }

        return report.joined(separator: "\n\n")
    }
}


extension BluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        log.default("%{public}@: %{public}@", #function, String(describing: central.state.rawValue))
        logBLE(event: "central_state_change", fields: ["cbState": central.state.rawValue])

        if case .poweredOn = central.state {
            for device in devices {
                if let uuid = reconnectWatchdog.peripheralUUID,
                   device.manager.peripheral.identifier.uuidString == uuid,
                   device.manager.peripheral.state == .disconnected
                {
                    logBLE(event: "watchdog_resume", podUUID: uuid)
                    reconnectWatchdog.resumeIfNeeded(isStillDisconnected: true)
                }
            }

            // bluetooth may have reset; update peripheral references
            for device in devices {
                if let newPeripheral = central.retrievePeripherals(withIdentifiers: [device.manager.peripheral.identifier]).first {
                    log.debug("Re-connecting to known peripheral %{public}@", newPeripheral.identifier.uuidString)
                    device.manager.peripheral = newPeripheral
                    if autoConnectIDs.contains(newPeripheral.identifier.uuidString) {
                        connectToPod(newPeripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
                    }
                }
            }

            updateConnections()
            
            if (discoveryModeEnabled || !hasDiscoveredAllAutoConnectDevices) && !manager.isScanning {
                startScanning()
            } else if !discoveryModeEnabled && manager.isScanning {
                stopScanning()
            }
        } else {
            logBLE(event: "watchdog_park", fields: ["cbState": central.state.rawValue])
            reconnectWatchdog.park()
        }

        for device in devices {
            device.manager.assertConfiguration()
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String : Any]) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        log.info("OmniBLE %{public}@: %{public}@", #function, dict)

        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            for peripheral in peripherals {
                let device = addPeripheral(peripheral, podAdvertisement: nil)
                
                if autoConnectIDs.contains(peripheral.identifier.uuidString) {
                    if peripheral.state == .connected {
                        connectionDelegate?.omnipodPeripheralWasRestored(manager: device.manager)
                    }
                } else if peripheral.state == .connected || peripheral.state == .connecting {
                    // For some reason iOS is maintaining a connection to a device that isn't in our list.
                    manager.cancelPeripheralConnection(peripheral)
                }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        log.debug("%{public}@: %{public}@, %{public}@", #function, peripheral, advertisementData)
        
        if let podAdvertisement = PodAdvertisement(advertisementData) {
            addPeripheral(peripheral, podAdvertisement: podAdvertisement)
            
            if discoveryModeEnabled && peripheral.state == .disconnected && podAdvertisement.pairable {
                // Connect to any pairable device, during discovery
                log.default("Connecting to pairable device %{public} in discovery mode", peripheral)
                manager.connect(peripheral, options: nil)
            } else if autoConnectIDs.contains(peripheral.identifier.uuidString) && peripheral.state == .disconnected {
                log.debug("Reonnecting to autoconnect device")
                connectToPod(peripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
            } else {
                log.info("Ignoring paired or unconnectable peripheral: %{public}@", peripheral)
            }
        } else {
            log.info("Ignoring peripheral with unexpected advertisement data: %{public}@", advertisementData)
        }
        
        if !discoveryModeEnabled && central.isScanning && hasDiscoveredAllAutoConnectDevices {
            log.debug("All peripherals discovered")
            stopScanning()
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        log.debug("%{public}@: %{public}@", #function, peripheral)

        logBLE(event: "watchdog_disarm", podUUID: peripheral.identifier.uuidString, fields: ["reason": "connect"])
        ConnectionDiagnosticsLogger.shared.clearSession()
        reconnectWatchdog.disarm()
        lastSilentReconnectAttemptByUUID.removeValue(forKey: peripheral.identifier.uuidString)
        expectingDeliberateCancel = false

        let peripheralUUID = peripheral.identifier.uuidString
        if usesConnectBootstrapHardeningV3(),
           connectingSinceByUUID[peripheralUUID] != nil
        {
            bootstrapSettleUntilByUUID[peripheralUUID] = Date().addingTimeInterval(ConnectBootstrapPolicy.postConnectingSettleInterval)
            logBLE(
                event: "bootstrap_settle_armed",
                podUUID: peripheralUUID,
                fields: ["settleSec": ConnectBootstrapPolicy.postConnectingSettleInterval]
            )
        }

        clearStuckConnectingTracking(for: peripheralUUID)
        recordPeripheralConnect(peripheralUUID: peripheralUUID)

        logBLE(event: "connected", podUUID: peripheral.identifier.uuidString, fields: ["peripheralState": peripheral.state.rawValue])

        // Proxy connection events to peripheral manager
        for device in devices where device.manager.peripheral.identifier == peripheral.identifier {
            device.manager.centralManager(central, didConnect: peripheral)
            connectionDelegate?.omnipodPeripheralDidConnect(manager: device.manager)

            // Get an RSSI reading for logging
            peripheral.readRSSI()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        // iOS 15.1+ uses the extended disconnect delegate below.
        if #available(iOS 15.1, *) {
            return
        }
        handleDisconnect(central, peripheral: peripheral, error: error, isReconnecting: false)
    }

    @available(iOS 15.1, *)
    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        timestamp: CFAbsoluteTime,
        isReconnecting: Bool,
        error: Error?
    ) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        handleDisconnect(
            central,
            peripheral: peripheral,
            error: error,
            isReconnecting: isReconnecting,
            timestamp: timestamp
        )
    }

    private func handleDisconnect(
        _ central: CBCentralManager,
        peripheral: CBPeripheral,
        error: Error?,
        isReconnecting: Bool,
        timestamp: CFAbsoluteTime? = nil
    ) {
        if let timestamp = timestamp {
            log.default(
                "didDisconnect ts=%{public}f reconnecting=%{public}@ error=%{public}@ %{public}@",
                timestamp,
                String(describing: isReconnecting),
                error?.localizedDescription ?? "None",
                peripheral.identifier.uuidString
            )
        } else {
            log.debug("%{public}@: error=%{public}@ %{public}@", "handleDisconnect", error?.localizedDescription ?? "None", peripheral)
        }

        for device in devices where device.manager.peripheral.identifier == peripheral.identifier {
            device.manager.centralManager(central, didDisconnect: peripheral, error: error)
        }

        connectionDelegate?.omnipodPeripheralDidDisconnect(peripheral: peripheral, error: error)

        let podUUID = peripheral.identifier.uuidString
        let isAutoconnect = autoConnectIDs.contains(podUUID)

        var disconnectFields: [String: Any] = [
            "error": error?.localizedDescription ?? "None",
            "isReconnecting": isReconnecting,
            "peripheralState": peripheral.state.rawValue,
            "isAutoconnect": isAutoconnect
        ]
        if let timestamp = timestamp {
            disconnectFields["timestamp"] = timestamp
        }
        logBLE(event: "disconnect", podUUID: podUUID, fields: disconnectFields)

        guard isAutoconnect else {
            logBLE(event: "reconnect_skipped", podUUID: podUUID, fields: ["reason": "not_autoconnect"])
            return
        }

        if expectingDeliberateCancel {
            expectingDeliberateCancel = false
            deliberateCancelPendingSinceByUUID.removeValue(forKey: podUUID)
            log.debug("ReconnectWatchdog deliberate cancel complete; issuing fresh connect")
            connectToPod(peripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
            logBLE(
                event: "reconnect_explicit",
                podUUID: podUUID,
                fields: ["autoReconnectEnabled": autoReconnectEnabledForConnect(), "source": "watchdog_deliberate_cancel"]
            )
            reconnectWatchdog.recordCycleCompleted()
            return
        }

        ConnectionDiagnosticsLogger.shared.startDisconnectSession(podUUID: podUUID)

        if ReconnectWatchdogPolicy.shouldArmWatchdog(
            usesReconnectWatchdog: usesReconnectWatchdog(),
            isAutoconnect: true,
            expectingDeliberateCancel: false
        ) {
            reconnectWatchdog.arm(peripheralUUID: podUUID)
            logBLE(event: "watchdog_arm", podUUID: podUUID)
        }

        if ReconnectWatchdogPolicy.shouldSkipExplicitConnect(isReconnecting: isReconnecting) {
            log.debug("System auto-reconnect in progress; skipping explicit connect")
            logBLE(event: "reconnect_skip_system", podUUID: podUUID, fields: ["isReconnecting": isReconnecting])
            return
        }

        log.debug("Reconnecting disconnected autoconnect peripheral")
        connectToPod(peripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
        logBLE(
            event: "reconnect_explicit",
            podUUID: podUUID,
            fields: ["autoReconnectEnabled": autoReconnectEnabledForConnect(), "source": "handle_disconnect"]
        )
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        log.error("%{public}@: %{public}@", #function, String(describing: error))
        logBLE(
            event: "fail_connect",
            podUUID: peripheral.identifier.uuidString,
            fields: ["error": error?.localizedDescription ?? "None"]
        )

        connectionDelegate?.omnipodPeripheralDidFailToConnect(peripheral: peripheral, error: error)

        if autoConnectIDs.contains(peripheral.identifier.uuidString) {
            connectToPod(peripheral, allowSystemAutoReconnect: !discoveryModeEnabled)
        }
    }
}
