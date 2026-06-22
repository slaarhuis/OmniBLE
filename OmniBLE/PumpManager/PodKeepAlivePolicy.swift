//
//  PodKeepAlivePolicy.swift
//  OmniBLE
//
//  Just-in-time pod keep-alive scheduling policy.
//

import CoreBluetooth
import Foundation
import os.log

/// Coordinates just-in-time keep-alive scheduling inputs.
enum PodKeepAliveScheduler {
    /// When true, always schedule a keep-alive ping (pairing, priming, cannula insertion).
    static var forceContinuousKeepAlive = false

    /// Estimated iAPS loop cycle interval (Config.loopIntervalFiveMinutes).
    static let loopCycleInterval: TimeInterval = 270

    static func nextAnticipatedNeed(from lastExchange: Date) -> Date? {
        if forceContinuousKeepAlive {
            return lastExchange
        }
        return lastExchange.addingTimeInterval(loopCycleInterval)
    }
}

struct PodKeepAlivePolicy {
    /// Pod firmware idle disconnect (observed contract).
    static let podIdleTimeout: TimeInterval = 180

    /// Fire the ping this long before the pod timer expires.
    static let guardInterval: TimeInterval = 10

    /// If the next anticipated need is further away than this and the user allows idle lapses, skip the ping.
    static let lapseHorizon: TimeInterval = podIdleTimeout

    enum Decision: Equatable {
        case ping(at: Date)
        case lapse
        case none
    }

    static func decide(
        lastExchange: Date,
        nextAnticipatedNeed: Date?,
        allowIdleLapse: Bool,
        forceContinuous: Bool = false,
        now: Date = Date()
    ) -> Decision {
        if forceContinuous {
            let deadline = lastExchange.addingTimeInterval(podIdleTimeout - guardInterval)
            return .ping(at: max(deadline, now))
        }

        let deadline = lastExchange.addingTimeInterval(podIdleTimeout - guardInterval)

        guard let need = nextAnticipatedNeed else {
            return allowIdleLapse ? .lapse : .ping(at: max(deadline, now))
        }

        // If the pod's window already covers the next need, no ping required.
        if need <= lastExchange.addingTimeInterval(podIdleTimeout) {
            return .none
        }

        // If the need is far away and lapses are allowed, let the link drop.
        if allowIdleLapse, need.timeIntervalSince(now) > lapseHorizon {
            return .lapse
        }

        return .ping(at: max(deadline, now))
    }

    /// Interval until the scheduled keep-alive action; nil means no timer should be armed.
    static func keepAliveTimerInterval(
        lastExchange: Date,
        allowIdleLapse: Bool,
        now: Date = Date()
    ) -> TimeInterval? {
        let decision = decide(
            lastExchange: lastExchange,
            nextAnticipatedNeed: PodKeepAliveScheduler.nextAnticipatedNeed(from: lastExchange),
            allowIdleLapse: allowIdleLapse,
            forceContinuous: PodKeepAliveScheduler.forceContinuousKeepAlive,
            now: now
        )

        switch decision {
        case .ping(let date):
            return max(1, date.timeIntervalSince(now))
        case .lapse, .none:
            return nil
        }
    }

    /// Returns true if a keep-alive ping should be skipped because the pod likely disconnected.
    static func shouldSkipKeepAlivePing(
        lastExchange: Date,
        now: Date = Date(),
        bypassForConnectBootstrap: Bool = false
    ) -> Bool {
        if bypassForConnectBootstrap {
            return false
        }
        return now.timeIntervalSince(lastExchange) >= podIdleTimeout
    }
}

// MARK: - Reconnect watchdog (Addendum A Option 4)

struct ReconnectBackoff {
    static let schedule: [TimeInterval] = [15, 30, 60]

    func delay(forCycleIndex index: Int) -> TimeInterval {
        guard !Self.schedule.isEmpty else { return 60 }
        if index < Self.schedule.count {
            return Self.schedule[index]
        }
        return Self.schedule.last!
    }
}

/// Pure policy helpers for unit testing.
enum ReconnectWatchdogPolicy {
    static func shouldArmWatchdog(
        usesReconnectWatchdog: Bool,
        isAutoconnect: Bool,
        expectingDeliberateCancel: Bool
    ) -> Bool {
        usesReconnectWatchdog && isAutoconnect && !expectingDeliberateCancel
    }

    /// Skip an explicit connect while CoreBluetooth reports a system reconnect in progress.
    static func shouldSkipExplicitConnect(isReconnecting: Bool) -> Bool {
        isReconnecting
    }

    /// `peripheralState` is `CBPeripheralState.rawValue` (0 = disconnected).
    static func shouldRecoverFromSilentDrop(
        peripheralState: Int,
        sessionName: String,
        isAutoconnect: Bool,
        discoveryModeEnabled: Bool
    ) -> Bool {
        guard isAutoconnect, !discoveryModeEnabled else { return false }
        guard peripheralState == 0 else { return false }
        guard sessionName != "Deactivate pod" else { return false }
        return true
    }
}

// MARK: - Reconnect stabilization (JIT + Reconnect Reset V2)

/// Reduces reconnect storms during CoreBluetooth flapping after a good exchange or fresh connect.
enum ReconnectStabilizationPolicy {
    /// Don't treat silent drops as real outages shortly after a successful pod exchange.
    static let postExchangeGracePeriod: TimeInterval = 45

    /// Don't issue explicit reconnect immediately after a fresh BLE connect.
    static let postConnectCooldown: TimeInterval = 30

    /// Minimum spacing between user force-reconnect while the watchdog is armed.
    static let forceReconnectWhileWatchdogMinInterval: TimeInterval = 30

    /// Churn detection window and threshold for backing off explicit reconnect.
    static let churnWindow: TimeInterval = 60
    static let churnConnectThreshold = 3

    /// Returns a diagnostic reason when explicit reconnect or watchdog recovery should be suppressed.
    static func suppressionReason(
        now: Date,
        lastSuccessfulExchange: Date?,
        lastConnectedAt: Date?,
        connectedEventsInChurnWindow: Int
    ) -> String? {
        suppressionReason(
            now: now,
            lastSuccessfulExchange: lastSuccessfulExchange,
            lastConnectedAt: lastConnectedAt,
            connectedEventsInChurnWindow: connectedEventsInChurnWindow,
            bypassGraceAndCooldown: false
        )
    }

    static func shouldRateLimitForceReconnect(
        now: Date,
        lastForceReconnectAt: Date?,
        watchdogArmed: Bool
    ) -> Bool {
        guard watchdogArmed, let lastForceReconnectAt else { return false }
        return now.timeIntervalSince(lastForceReconnectAt) < forceReconnectWhileWatchdogMinInterval
    }

    /// V3: during a real outage, grace and connect cooldown block recovery more than they help.
    static func shouldBypassGraceAndCooldown(
        now: Date,
        lastSuccessfulExchange: Date?,
        watchdogArmed: Bool,
        outageExchangeAgeThreshold: TimeInterval = DeepStackResetPolicy.outageExchangeAgeThreshold
    ) -> Bool {
        guard watchdogArmed else { return false }
        guard let lastSuccessfulExchange, lastSuccessfulExchange != .distantPast else {
            return true
        }
        return now.timeIntervalSince(lastSuccessfulExchange) >= outageExchangeAgeThreshold
    }

    /// Returns a diagnostic reason when explicit reconnect or watchdog recovery should be suppressed.
    static func suppressionReason(
        now: Date,
        lastSuccessfulExchange: Date?,
        lastConnectedAt: Date?,
        connectedEventsInChurnWindow: Int,
        bypassGraceAndCooldown: Bool = false
    ) -> String? {
        if !bypassGraceAndCooldown {
            if let lastExchange = lastSuccessfulExchange,
               now.timeIntervalSince(lastExchange) < postExchangeGracePeriod
            {
                return "post_exchange_grace"
            }

            if let lastConnected = lastConnectedAt,
               now.timeIntervalSince(lastConnected) < postConnectCooldown
            {
                return "post_connect_cooldown"
            }
        }

        if !bypassGraceAndCooldown,
           connectedEventsInChurnWindow >= churnConnectThreshold
        {
            return "connect_churn"
        }

        return nil
    }
}

// MARK: - Outage recovery mode (JIT + Reconnect Reset V3)

/// Distinguishes genuine out-of-range disconnect from phantom-link wedge during stale-exchange outages.
enum OutageRecoveryMode {
    static let exchangeAgeThreshold: TimeInterval = DeepStackResetPolicy.outageExchangeAgeThreshold

    /// Faster stuck-connecting escalation while a confirmed outage is active.
    static let stuckConnectingThreshold: TimeInterval = 15

    static func isActive(
        now: Date,
        lastSuccessfulExchange: Date?,
        watchdogArmed: Bool
    ) -> Bool {
        ReconnectStabilizationPolicy.shouldBypassGraceAndCooldown(
            now: now,
            lastSuccessfulExchange: lastSuccessfulExchange,
            watchdogArmed: watchdogArmed,
            outageExchangeAgeThreshold: exchangeAgeThreshold
        )
    }

    /// Patient path: ps=0 during outage — watchdog reconnect only, no bootstrap link-reset spam.
    static func shouldSkipBootstrapLinkReset(
        isOutageActive: Bool,
        peripheralState: CBPeripheralState
    ) -> Bool {
        isOutageActive && peripheralState == .disconnected
    }
}

// MARK: - Stuck connecting escalation (JIT + Reconnect Reset V2)

/// Detects CoreBluetooth `.connecting` limbo and missing `didDisconnect` after deliberate cancel.
enum StuckConnectingEscalationPolicy {
    /// Escalate when the link has been `.connecting` this long without reaching `.connected`.
    static let stuckConnectingThreshold: TimeInterval = 45

    /// After a deliberate cancel, escalate if `didDisconnect` never arrives.
    static let deliberateCancelTimeout: TimeInterval = 10

    /// Minimum spacing between escalations for the same peripheral.
    static let minEscalationInterval: TimeInterval = 60

    static func shouldEscalateStuckConnecting(
        now: Date,
        connectingSince: Date,
        peripheralState: CBPeripheralState,
        lastEscalationAt: Date?,
        outageRecoveryActive: Bool = false
    ) -> Bool {
        guard peripheralState == .connecting else { return false }
        let threshold = outageRecoveryActive
            ? OutageRecoveryMode.stuckConnectingThreshold
            : stuckConnectingThreshold
        guard now.timeIntervalSince(connectingSince) >= threshold else { return false }
        if let lastEscalationAt, now.timeIntervalSince(lastEscalationAt) < minEscalationInterval {
            return false
        }
        return true
    }

    static func shouldEscalateDeliberateCancelTimeout(
        now: Date,
        deliberateCancelSince: Date,
        peripheralState: CBPeripheralState,
        expectingDeliberateCancel: Bool,
        lastEscalationAt: Date?
    ) -> Bool {
        guard expectingDeliberateCancel else { return false }
        guard peripheralState == .connecting || peripheralState == .connected else { return false }
        guard now.timeIntervalSince(deliberateCancelSince) >= deliberateCancelTimeout else { return false }
        if let lastEscalationAt, now.timeIntervalSince(lastEscalationAt) < minEscalationInterval {
            return false
        }
        return true
    }
}

// MARK: - Connect bootstrap (JIT + Reconnect Reset V2 / V3)

/// Post-connect status fetch timing and retry after flaky BLE recovery.
enum ConnectBootstrapPolicy {
    /// Let the link settle after stuck-connecting escalation before the first bootstrap fetch.
    static let postEscalationDeferInterval: TimeInterval = 8

    /// V3: let the link settle after a connect that followed `.connecting` / connecting_wait.
    static let postConnectingSettleInterval: TimeInterval = 4

    /// Retry bootstrap when status fetch fails with pod not connected (V2).
    static let maxRetryAttempts = 3
    static let retryInterval: TimeInterval = 2

    /// V3: more patient bootstrap retries after immediate post-connect flop.
    static let maxRetryAttemptsV3 = 5
    static let retryIntervalV3: TimeInterval = 3

    /// Additional delay before the first fetch when still inside the post-escalation window.
    static func additionalDeferAfterEscalation(now: Date, lastEscalationAt: Date?) -> TimeInterval {
        guard let lastEscalationAt else { return 0 }
        let settleAt = lastEscalationAt.addingTimeInterval(postEscalationDeferInterval)
        guard now < settleAt else { return 0 }
        return settleAt.timeIntervalSince(now)
    }

    /// V3: additional delay before the first fetch when connect followed a connecting episode.
    static func additionalDeferAfterConnectingSettle(now: Date, settleUntil: Date?) -> TimeInterval {
        guard let settleUntil else { return 0 }
        guard now < settleUntil else { return 0 }
        return settleUntil.timeIntervalSince(now)
    }

    static func maxRetryAttempts(v3Hardening: Bool) -> Int {
        v3Hardening ? maxRetryAttemptsV3 : maxRetryAttempts
    }

    static func retryInterval(v3Hardening: Bool) -> TimeInterval {
        v3Hardening ? retryIntervalV3 : retryInterval
    }

    static func shouldRetryBootstrap(attempt: Int, error: PodCommsError, v3Hardening: Bool = false) -> Bool {
        guard attempt < maxRetryAttempts(v3Hardening: v3Hardening) else { return false }
        if case .podNotConnected = error { return true }
        return false
    }

    /// V3: all bootstrap retries failed with pod-not-connected on a phantom or dead link.
    static func isBootstrapExhausted(attempt: Int, error: PodCommsError, v3Hardening: Bool) -> Bool {
        guard v3Hardening else { return false }
        guard case .podNotConnected = error else { return false }
        return attempt >= maxRetryAttempts(v3Hardening: true)
    }

    /// V3: auto link reset after bootstrap exhaustion (mirrors kill-app recovery).
    static let maxExhaustionEscalationsPerEpisode = 1

    static func shouldEscalateAfterBootstrapExhaustion(
        exhaustionCountInEpisode: Int,
        lastEscalationAt: Date?,
        now: Date = Date()
    ) -> Bool {
        guard exhaustionCountInEpisode < maxExhaustionEscalationsPerEpisode else { return false }
        if let lastEscalationAt,
           now.timeIntervalSince(lastEscalationAt) < StuckConnectingEscalationPolicy.minEscalationInterval
        {
            return false
        }
        return true
    }
}

// MARK: - Deep stack reset (JIT + Reconnect Reset V3)

/// Tier-2 recovery when bootstrap link reset fails to produce a pod session.
enum DeepStackResetPolicy {
    static let linkResetsBeforeDeepReset = 2
    static let minIntervalBetweenDeepResets: TimeInterval = 120
    static let maxDeepResetsPerOutage = 3
    static let outageExchangeAgeThreshold: TimeInterval = 180
    static let postDeepResetSettleInterval: TimeInterval = 3
    static let deepResetCheckDelay: TimeInterval = 90
    static let deepResetCheckDelayDuringOutage: TimeInterval = 30

    static func deepResetCheckDelay(exchangeAgeSec: TimeInterval) -> TimeInterval {
        exchangeAgeSec >= outageExchangeAgeThreshold
            ? deepResetCheckDelayDuringOutage
            : deepResetCheckDelay
    }

    static func shouldPerformDeepReset(
        linkResetsWithoutSession: Int,
        deepResetsInOutage: Int,
        lastDeepResetAt: Date?,
        now: Date = Date()
    ) -> Bool {
        guard linkResetsWithoutSession >= linkResetsBeforeDeepReset else { return false }
        guard deepResetsInOutage < maxDeepResetsPerOutage else { return false }
        if let lastDeepResetAt,
           now.timeIntervalSince(lastDeepResetAt) < minIntervalBetweenDeepResets
        {
            return false
        }
        return true
    }
}

// MARK: - Pod comms connecting wait (JIT + Reconnect Reset V2 / V3)

/// Briefly defer session start while CoreBluetooth reports `.connecting` (V2/V3).
enum PodCommsConnectingWaitPolicy {
    static let waitInterval: TimeInterval = 4
    static let maxWaitRounds = 2

    static func shouldWaitForConnecting(
        peripheralState: CBPeripheralState,
        stabilizationEnabled: Bool,
        waitRoundsRemaining: Int
    ) -> Bool {
        stabilizationEnabled
            && peripheralState == .connecting
            && waitRoundsRemaining > 0
    }
}

final class ReconnectWatchdog {
    private let log = OSLog(category: "ReconnectWatchdog")
    private let queue: DispatchQueue
    private let backoff = ReconnectBackoff()

    private var timer: DispatchSourceTimer?
    private(set) var peripheralUUID: String?
    private var cycleIndex = 0
    private var disconnectTime: Date?
    private var parked = false

    var onCycleDue: ((_ peripheralUUID: String, _ cycleIndex: Int, _ elapsedSinceDisconnect: TimeInterval) -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    var isArmed: Bool {
        peripheralUUID != nil && !parked
    }

    func arm(peripheralUUID: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        disarm()
        self.peripheralUUID = peripheralUUID
        cycleIndex = 0
        disconnectTime = Date()
        parked = false
        scheduleNextTimer()
    }

    func disarm() {
        dispatchPrecondition(condition: .onQueue(queue))
        timer?.cancel()
        timer = nil
        peripheralUUID = nil
        cycleIndex = 0
        disconnectTime = nil
        parked = false
    }

    func park() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard peripheralUUID != nil else { return }
        parked = true
        timer?.cancel()
        timer = nil
    }

    func resumeIfNeeded(isStillDisconnected: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard parked, peripheralUUID != nil, isStillDisconnected else { return }
        parked = false
        scheduleNextTimer()
    }

    func recordCycleCompleted() {
        dispatchPrecondition(condition: .onQueue(queue))
        cycleIndex += 1
        scheduleNextTimer()
    }

    private func scheduleNextTimer() {
        timer?.cancel()
        timer = nil

        guard !parked, let uuid = peripheralUUID else { return }

        let delay = backoff.delay(forCycleIndex: cycleIndex)
        let elapsed = disconnectTime.map { Date().timeIntervalSince($0) } ?? 0

        log.default(
            "Scheduling reconnect cycle %{public}d in %{public}f s (elapsed %{public}f s) for %{public}@",
            cycleIndex,
            delay,
            elapsed,
            uuid
        )

        let newTimer = DispatchSource.makeTimerSource(flags: [], queue: queue)
        newTimer.schedule(deadline: .now() + delay)
        newTimer.setEventHandler { [weak self] in
            guard let self = self, let uuid = self.peripheralUUID else { return }
            let elapsed = self.disconnectTime.map { Date().timeIntervalSince($0) } ?? 0
            self.onCycleDue?(uuid, self.cycleIndex, elapsed)
        }
        newTimer.resume()
        timer = newTimer
    }
}
