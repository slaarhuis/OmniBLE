//
//  PodKeepAlivePolicyTests.swift
//  OmniBLETests
//

import XCTest
@testable import OmniBLE

class PodKeepAlivePolicyTests: XCTestCase {

    override func tearDown() {
        PodKeepAliveScheduler.forceContinuousKeepAlive = false
        UserDefaults.standard.removeObject(forKey: ConnectionDiagnosticsLogger.enabledUserDefaultsKey)
        super.tearDown()
    }

    func testForceContinuousAlwaysPings() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)
        let decision = PodKeepAlivePolicy.decide(
            lastExchange: lastExchange,
            nextAnticipatedNeed: lastExchange.addingTimeInterval(600),
            allowIdleLapse: false,
            forceContinuous: true,
            now: lastExchange
        )

        guard case .ping(let at) = decision else {
            return XCTFail("Expected ping decision")
        }
        XCTAssertEqual(at, lastExchange.addingTimeInterval(170), accuracy: 0.001)
    }

    func testNextNeedWithinWindowReturnsNone() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)
        let need = lastExchange.addingTimeInterval(120)

        let decision = PodKeepAlivePolicy.decide(
            lastExchange: lastExchange,
            nextAnticipatedNeed: need,
            allowIdleLapse: false,
            now: lastExchange
        )

        XCTAssertEqual(decision, .none)
    }

    func testNextNeedAfterWindowSchedulesPingAtGuardDeadline() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)
        let need = lastExchange.addingTimeInterval(270)

        let decision = PodKeepAlivePolicy.decide(
            lastExchange: lastExchange,
            nextAnticipatedNeed: need,
            allowIdleLapse: false,
            now: lastExchange
        )

        guard case .ping(let at) = decision else {
            return XCTFail("Expected ping decision")
        }
        XCTAssertEqual(at, lastExchange.addingTimeInterval(170), accuracy: 0.001)
    }

    func testAllowIdleLapseWhenNeedIsFarAway() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)
        let now = lastExchange.addingTimeInterval(5)
        let need = now.addingTimeInterval(300)

        let decision = PodKeepAlivePolicy.decide(
            lastExchange: lastExchange,
            nextAnticipatedNeed: need,
            allowIdleLapse: true,
            now: now
        )

        XCTAssertEqual(decision, .lapse)
    }

    func testNoAnticipatedNeedWithoutIdleLapsePings() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)

        let decision = PodKeepAlivePolicy.decide(
            lastExchange: lastExchange,
            nextAnticipatedNeed: nil,
            allowIdleLapse: false,
            now: lastExchange
        )

        guard case .ping(let at) = decision else {
            return XCTFail("Expected ping decision")
        }
        XCTAssertEqual(at, lastExchange.addingTimeInterval(170), accuracy: 0.001)
    }

    func testNoAnticipatedNeedWithIdleLapseLapses() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)

        let decision = PodKeepAlivePolicy.decide(
            lastExchange: lastExchange,
            nextAnticipatedNeed: nil,
            allowIdleLapse: true,
            now: lastExchange
        )

        XCTAssertEqual(decision, .lapse)
    }

    func testKeepAliveTimerIntervalUsesLoopCycleNeed() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)
        let interval = PodKeepAlivePolicy.keepAliveTimerInterval(
            lastExchange: lastExchange,
            allowIdleLapse: false,
            now: lastExchange
        )

        XCTAssertEqual(interval, 170, accuracy: 0.001)
    }

    func testShouldSkipKeepAlivePingAfterIdleTimeout() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)
        let now = lastExchange.addingTimeInterval(180)

        XCTAssertTrue(PodKeepAlivePolicy.shouldSkipKeepAlivePing(lastExchange: lastExchange, now: now))
    }

    func testConnectBootstrapBypassesKeepAlivePingSkipDespiteStaleExchange() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)
        let now = lastExchange.addingTimeInterval(5_000)

        XCTAssertTrue(PodKeepAlivePolicy.shouldSkipKeepAlivePing(lastExchange: lastExchange, now: now))
        XCTAssertFalse(
            PodKeepAlivePolicy.shouldSkipKeepAlivePing(
                lastExchange: lastExchange,
                now: now,
                bypassForConnectBootstrap: true
            )
        )
    }

    func testSchedulerNextAnticipatedNeedUsesLoopInterval() {
        let lastExchange = Date(timeIntervalSince1970: 1_000)
        let need = PodKeepAliveScheduler.nextAnticipatedNeed(from: lastExchange)

        XCTAssertEqual(need, lastExchange.addingTimeInterval(270), accuracy: 0.001)
    }

    func testSchedulerForceContinuousReturnsLastExchange() {
        PodKeepAliveScheduler.forceContinuousKeepAlive = true
        let lastExchange = Date(timeIntervalSince1970: 1_000)

        XCTAssertEqual(PodKeepAliveScheduler.nextAnticipatedNeed(from: lastExchange), lastExchange)
    }

    func testJustInTimeUsesJustInTimePolicyOnly() {
        XCTAssertTrue(PodKeepAlive.justInTime.usesJustInTimePolicy)
        XCTAssertFalse(PodKeepAlive.justInTime.usesSystemAutoReconnect)
        XCTAssertTrue(PodKeepAlive.justInTime.supportsAllowIdleLapse)
        XCTAssertTrue(PodKeepAlive.justInTime.usesSilentTuneBackground)
    }

    func testJustInTimeSystemAutoReconnectSharesJitBehavior() {
        XCTAssertTrue(PodKeepAlive.justInTimeSystemAutoReconnect.usesJustInTimePolicy)
        XCTAssertTrue(PodKeepAlive.justInTimeSystemAutoReconnect.usesSystemAutoReconnect)
        XCTAssertFalse(PodKeepAlive.justInTimeSystemAutoReconnect.usesReconnectWatchdog)
        XCTAssertTrue(PodKeepAlive.justInTimeSystemAutoReconnect.supportsAllowIdleLapse)
        XCTAssertTrue(PodKeepAlive.justInTimeSystemAutoReconnect.usesSilentTuneBackground)
    }

    func testJustInTimeReconnectResetIncludesWatchdogAndAutoReconnect() {
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectReset.usesJustInTimePolicy)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectReset.usesSystemAutoReconnect)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectReset.usesReconnectWatchdog)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectReset.supportsAllowIdleLapse)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectReset.usesSilentTuneBackground)
        XCTAssertFalse(PodKeepAlive.justInTimeReconnectReset.usesReconnectStabilizationV2)
        XCTAssertFalse(PodKeepAlive.justInTimeReconnectReset.alwaysFetchStatusOnConnect)
    }

    func testJustInTimeReconnectResetV2AddsStabilizationOnTopOfReconnectReset() {
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV2.usesJustInTimePolicy)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV2.usesSystemAutoReconnect)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV2.usesReconnectWatchdog)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV2.usesReconnectStabilizationV2)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV2.usesReconnectStabilization)
        XCTAssertFalse(PodKeepAlive.justInTimeReconnectResetV2.usesConnectBootstrapHardeningV3)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV2.alwaysFetchStatusOnConnect)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV2.usesSilentTuneBackground)
    }

    func testJustInTimeReconnectResetV3IncludesV2StabilizationPlusBootstrapHardening() {
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV3.usesJustInTimePolicy)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV3.usesSystemAutoReconnect)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV3.usesReconnectWatchdog)
        XCTAssertFalse(PodKeepAlive.justInTimeReconnectResetV3.usesReconnectStabilizationV2)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV3.usesReconnectStabilization)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV3.usesConnectBootstrapHardeningV3)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV3.alwaysFetchStatusOnConnect)
        XCTAssertTrue(PodKeepAlive.justInTimeReconnectResetV3.usesSilentTuneBackground)
    }

    func testReconnectStabilizationPostExchangeGrace() {
        let now = Date(timeIntervalSince1970: 10_000)
        let lastExchange = now.addingTimeInterval(-20)

        XCTAssertEqual(
            ReconnectStabilizationPolicy.suppressionReason(
                now: now,
                lastSuccessfulExchange: lastExchange,
                lastConnectedAt: nil,
                connectedEventsInChurnWindow: 0
            ),
            "post_exchange_grace"
        )
    }

    func testReconnectStabilizationPostConnectCooldown() {
        let now = Date(timeIntervalSince1970: 10_000)
        let lastConnected = now.addingTimeInterval(-10)

        XCTAssertEqual(
            ReconnectStabilizationPolicy.suppressionReason(
                now: now,
                lastSuccessfulExchange: nil,
                lastConnectedAt: lastConnected,
                connectedEventsInChurnWindow: 0
            ),
            "post_connect_cooldown"
        )
    }

    func testReconnectStabilizationConnectChurn() {
        let now = Date(timeIntervalSince1970: 10_000)

        XCTAssertEqual(
            ReconnectStabilizationPolicy.suppressionReason(
                now: now,
                lastSuccessfulExchange: nil,
                lastConnectedAt: nil,
                connectedEventsInChurnWindow: 3
            ),
            "connect_churn"
        )
    }

    func testReconnectStabilizationNoSuppressionWhenStable() {
        let now = Date(timeIntervalSince1970: 10_000)
        let lastExchange = now.addingTimeInterval(-120)
        let lastConnected = now.addingTimeInterval(-60)

        XCTAssertNil(
            ReconnectStabilizationPolicy.suppressionReason(
                now: now,
                lastSuccessfulExchange: lastExchange,
                lastConnectedAt: lastConnected,
                connectedEventsInChurnWindow: 1
            )
        )
    }

    func testReconnectStabilizationForceReconnectRateLimitWhileWatchdogArmed() {
        let now = Date(timeIntervalSince1970: 10_000)
        let lastForce = now.addingTimeInterval(-10)

        XCTAssertTrue(
            ReconnectStabilizationPolicy.shouldRateLimitForceReconnect(
                now: now,
                lastForceReconnectAt: lastForce,
                watchdogArmed: true
            )
        )
        XCTAssertFalse(
            ReconnectStabilizationPolicy.shouldRateLimitForceReconnect(
                now: now,
                lastForceReconnectAt: lastForce,
                watchdogArmed: false
            )
        )
    }

    func testStuckConnectingEscalationAfterThreshold() {
        let now = Date(timeIntervalSince1970: 10_000)
        let connectingSince = now.addingTimeInterval(-46)

        XCTAssertTrue(
            StuckConnectingEscalationPolicy.shouldEscalateStuckConnecting(
                now: now,
                connectingSince: connectingSince,
                peripheralState: .connecting,
                lastEscalationAt: nil
            )
        )
        XCTAssertFalse(
            StuckConnectingEscalationPolicy.shouldEscalateStuckConnecting(
                now: now,
                connectingSince: now.addingTimeInterval(-20),
                peripheralState: .connecting,
                lastEscalationAt: nil
            )
        )
        XCTAssertFalse(
            StuckConnectingEscalationPolicy.shouldEscalateStuckConnecting(
                now: now,
                connectingSince: connectingSince,
                peripheralState: .disconnected,
                lastEscalationAt: nil
            )
        )
    }

    func testStuckConnectingEscalationRespectsMinInterval() {
        let now = Date(timeIntervalSince1970: 10_000)
        let connectingSince = now.addingTimeInterval(-120)
        let lastEscalation = now.addingTimeInterval(-30)

        XCTAssertFalse(
            StuckConnectingEscalationPolicy.shouldEscalateStuckConnecting(
                now: now,
                connectingSince: connectingSince,
                peripheralState: .connecting,
                lastEscalationAt: lastEscalation
            )
        )
    }

    func testDeliberateCancelTimeoutEscalation() {
        let now = Date(timeIntervalSince1970: 10_000)
        let cancelSince = now.addingTimeInterval(-11)

        XCTAssertTrue(
            StuckConnectingEscalationPolicy.shouldEscalateDeliberateCancelTimeout(
                now: now,
                deliberateCancelSince: cancelSince,
                peripheralState: .connecting,
                expectingDeliberateCancel: true,
                lastEscalationAt: nil
            )
        )
        XCTAssertFalse(
            StuckConnectingEscalationPolicy.shouldEscalateDeliberateCancelTimeout(
                now: now,
                deliberateCancelSince: now.addingTimeInterval(-5),
                peripheralState: .connecting,
                expectingDeliberateCancel: true,
                lastEscalationAt: nil
            )
        )
        XCTAssertFalse(
            StuckConnectingEscalationPolicy.shouldEscalateDeliberateCancelTimeout(
                now: now,
                deliberateCancelSince: cancelSince,
                peripheralState: .connecting,
                expectingDeliberateCancel: false,
                lastEscalationAt: nil
            )
        )
    }

    func testConnectBootstrapDeferAfterEscalation() {
        let escalationAt = Date(timeIntervalSince1970: 10_000)
        let nowInsideWindow = escalationAt.addingTimeInterval(3)
        let nowAfterWindow = escalationAt.addingTimeInterval(9)

        XCTAssertEqual(
            ConnectBootstrapPolicy.additionalDeferAfterEscalation(now: nowInsideWindow, lastEscalationAt: escalationAt),
            5,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ConnectBootstrapPolicy.additionalDeferAfterEscalation(now: nowAfterWindow, lastEscalationAt: escalationAt),
            0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ConnectBootstrapPolicy.additionalDeferAfterEscalation(now: nowInsideWindow, lastEscalationAt: nil),
            0,
            accuracy: 0.001
        )
    }

    func testConnectBootstrapRetryPolicy() {
        XCTAssertTrue(
            ConnectBootstrapPolicy.shouldRetryBootstrap(attempt: 1, error: .podNotConnected)
        )
        XCTAssertFalse(
            ConnectBootstrapPolicy.shouldRetryBootstrap(attempt: 3, error: .podNotConnected)
        )
        XCTAssertFalse(
            ConnectBootstrapPolicy.shouldRetryBootstrap(attempt: 1, error: .noResponse)
        )
    }

    func testConnectBootstrapDeferAfterConnectingSettle() {
        let settleUntil = Date(timeIntervalSince1970: 10_004)
        let nowInsideWindow = Date(timeIntervalSince1970: 10_001)
        let nowAfterWindow = Date(timeIntervalSince1970: 10_005)

        XCTAssertEqual(
            ConnectBootstrapPolicy.additionalDeferAfterConnectingSettle(now: nowInsideWindow, settleUntil: settleUntil),
            3,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ConnectBootstrapPolicy.additionalDeferAfterConnectingSettle(now: nowAfterWindow, settleUntil: settleUntil),
            0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ConnectBootstrapPolicy.additionalDeferAfterConnectingSettle(now: nowInsideWindow, settleUntil: nil),
            0,
            accuracy: 0.001
        )
    }

    func testConnectBootstrapRetryPolicyV3() {
        XCTAssertTrue(
            ConnectBootstrapPolicy.shouldRetryBootstrap(attempt: 1, error: .podNotConnected, v3Hardening: true)
        )
        XCTAssertTrue(
            ConnectBootstrapPolicy.shouldRetryBootstrap(attempt: 4, error: .podNotConnected, v3Hardening: true)
        )
        XCTAssertFalse(
            ConnectBootstrapPolicy.shouldRetryBootstrap(attempt: 5, error: .podNotConnected, v3Hardening: true)
        )
        XCTAssertEqual(ConnectBootstrapPolicy.maxRetryAttempts(v3Hardening: true), 5)
        XCTAssertEqual(ConnectBootstrapPolicy.retryInterval(v3Hardening: true), 3)
    }

    func testConnectBootstrapExhaustionEscalationPolicyV3() {
        XCTAssertTrue(
            ConnectBootstrapPolicy.isBootstrapExhausted(attempt: 5, error: .podNotConnected, v3Hardening: true)
        )
        XCTAssertFalse(
            ConnectBootstrapPolicy.isBootstrapExhausted(attempt: 4, error: .podNotConnected, v3Hardening: true)
        )
        XCTAssertFalse(
            ConnectBootstrapPolicy.isBootstrapExhausted(attempt: 5, error: .podNotConnected, v3Hardening: false)
        )
        XCTAssertFalse(
            ConnectBootstrapPolicy.isBootstrapExhausted(attempt: 5, error: .noResponse, v3Hardening: true)
        )

        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertTrue(
            ConnectBootstrapPolicy.shouldEscalateAfterBootstrapExhaustion(
                exhaustionCountInEpisode: 0,
                lastEscalationAt: nil,
                now: now
            )
        )
        XCTAssertFalse(
            ConnectBootstrapPolicy.shouldEscalateAfterBootstrapExhaustion(
                exhaustionCountInEpisode: 1,
                lastEscalationAt: nil,
                now: now
            )
        )
        XCTAssertFalse(
            ConnectBootstrapPolicy.shouldEscalateAfterBootstrapExhaustion(
                exhaustionCountInEpisode: 0,
                lastEscalationAt: now.addingTimeInterval(-30),
                now: now
            )
        )
        XCTAssertTrue(
            ConnectBootstrapPolicy.shouldEscalateAfterBootstrapExhaustion(
                exhaustionCountInEpisode: 0,
                lastEscalationAt: now.addingTimeInterval(-90),
                now: now
            )
        )
    }

    func testDeepStackResetPolicyV3() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertTrue(
            DeepStackResetPolicy.shouldPerformDeepReset(
                linkResetsWithoutSession: 2,
                deepResetsInOutage: 0,
                lastDeepResetAt: nil,
                now: now
            )
        )
        XCTAssertFalse(
            DeepStackResetPolicy.shouldPerformDeepReset(
                linkResetsWithoutSession: 1,
                deepResetsInOutage: 0,
                lastDeepResetAt: nil,
                now: now
            )
        )
        XCTAssertFalse(
            DeepStackResetPolicy.shouldPerformDeepReset(
                linkResetsWithoutSession: 5,
                deepResetsInOutage: 3,
                lastDeepResetAt: nil,
                now: now
            )
        )
        XCTAssertFalse(
            DeepStackResetPolicy.shouldPerformDeepReset(
                linkResetsWithoutSession: 2,
                deepResetsInOutage: 0,
                lastDeepResetAt: now.addingTimeInterval(-60),
                now: now
            )
        )
        XCTAssertTrue(
            DeepStackResetPolicy.shouldPerformDeepReset(
                linkResetsWithoutSession: 2,
                deepResetsInOutage: 0,
                lastDeepResetAt: now.addingTimeInterval(-150),
                now: now
            )
        )
    }

    func testOutageAwareSuppressionBypassV3() {
        let now = Date(timeIntervalSince1970: 10_000)
        let staleExchange = now.addingTimeInterval(-300)
        let recentConnect = now.addingTimeInterval(-5)

        XCTAssertTrue(
            ReconnectStabilizationPolicy.shouldBypassGraceAndCooldown(
                now: now,
                lastSuccessfulExchange: staleExchange,
                watchdogArmed: true
            )
        )
        XCTAssertFalse(
            ReconnectStabilizationPolicy.shouldBypassGraceAndCooldown(
                now: now,
                lastSuccessfulExchange: staleExchange,
                watchdogArmed: false
            )
        )

        XCTAssertNil(
            ReconnectStabilizationPolicy.suppressionReason(
                now: now,
                lastSuccessfulExchange: staleExchange,
                lastConnectedAt: recentConnect,
                connectedEventsInChurnWindow: 0,
                bypassGraceAndCooldown: true
            )
        )
        XCTAssertEqual(
            ReconnectStabilizationPolicy.suppressionReason(
                now: now,
                lastSuccessfulExchange: staleExchange,
                lastConnectedAt: recentConnect,
                connectedEventsInChurnWindow: 0,
                bypassGraceAndCooldown: false
            ),
            "post_connect_cooldown"
        )
        XCTAssertNil(
            ReconnectStabilizationPolicy.suppressionReason(
                now: now,
                lastSuccessfulExchange: staleExchange,
                lastConnectedAt: recentConnect,
                connectedEventsInChurnWindow: 3,
                bypassGraceAndCooldown: true
            )
        )
    }

    func testOutageRecoveryModeV3() {
        let now = Date(timeIntervalSince1970: 10_000)
        let staleExchange = now.addingTimeInterval(-300)
        let freshExchange = now.addingTimeInterval(-30)

        XCTAssertTrue(
            OutageRecoveryMode.isActive(
                now: now,
                lastSuccessfulExchange: staleExchange,
                watchdogArmed: true
            )
        )
        XCTAssertFalse(
            OutageRecoveryMode.isActive(
                now: now,
                lastSuccessfulExchange: freshExchange,
                watchdogArmed: true
            )
        )
        XCTAssertFalse(
            OutageRecoveryMode.isActive(
                now: now,
                lastSuccessfulExchange: staleExchange,
                watchdogArmed: false
            )
        )
        XCTAssertTrue(
            OutageRecoveryMode.shouldSkipBootstrapLinkReset(
                isOutageActive: true,
                peripheralState: .disconnected
            )
        )
        XCTAssertFalse(
            OutageRecoveryMode.shouldSkipBootstrapLinkReset(
                isOutageActive: true,
                peripheralState: .connected
            )
        )
    }

    func testStuckConnectingEscalationOutageThresholdV3() {
        let now = Date(timeIntervalSince1970: 10_000)
        let connectingSince = now.addingTimeInterval(-20)

        XCTAssertTrue(
            StuckConnectingEscalationPolicy.shouldEscalateStuckConnecting(
                now: now,
                connectingSince: connectingSince,
                peripheralState: .connecting,
                lastEscalationAt: nil,
                outageRecoveryActive: true
            )
        )
        XCTAssertFalse(
            StuckConnectingEscalationPolicy.shouldEscalateStuckConnecting(
                now: now,
                connectingSince: connectingSince,
                peripheralState: .connecting,
                lastEscalationAt: nil,
                outageRecoveryActive: false
            )
        )
    }

    func testDeepStackResetCheckDelayDuringOutageV3() {
        XCTAssertEqual(
            DeepStackResetPolicy.deepResetCheckDelay(exchangeAgeSec: 200),
            DeepStackResetPolicy.deepResetCheckDelayDuringOutage,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DeepStackResetPolicy.deepResetCheckDelay(exchangeAgeSec: 60),
            DeepStackResetPolicy.deepResetCheckDelay,
            accuracy: 0.001
        )
    }

    func testPodCommsConnectingWaitPolicyV2Only() {
        XCTAssertTrue(
            PodCommsConnectingWaitPolicy.shouldWaitForConnecting(
                peripheralState: .connecting,
                stabilizationEnabled: true,
                waitRoundsRemaining: 2
            )
        )
        XCTAssertFalse(
            PodCommsConnectingWaitPolicy.shouldWaitForConnecting(
                peripheralState: .connecting,
                stabilizationEnabled: false,
                waitRoundsRemaining: 2
            )
        )
        XCTAssertFalse(
            PodCommsConnectingWaitPolicy.shouldWaitForConnecting(
                peripheralState: .disconnected,
                stabilizationEnabled: true,
                waitRoundsRemaining: 2
            )
        )
        XCTAssertFalse(
            PodCommsConnectingWaitPolicy.shouldWaitForConnecting(
                peripheralState: .connecting,
                stabilizationEnabled: true,
                waitRoundsRemaining: 0
            )
        )
    }

    func testReconnectBackoffSchedule() {
        let backoff = ReconnectBackoff()
        XCTAssertEqual(backoff.delay(forCycleIndex: 0), 15, accuracy: 0.001)
        XCTAssertEqual(backoff.delay(forCycleIndex: 1), 30, accuracy: 0.001)
        XCTAssertEqual(backoff.delay(forCycleIndex: 2), 60, accuracy: 0.001)
        XCTAssertEqual(backoff.delay(forCycleIndex: 5), 60, accuracy: 0.001)
    }

    func testReconnectWatchdogPolicyArmsWhenEnabled() {
        XCTAssertTrue(
            ReconnectWatchdogPolicy.shouldArmWatchdog(
                usesReconnectWatchdog: true,
                isAutoconnect: true,
                expectingDeliberateCancel: false
            )
        )
        XCTAssertFalse(
            ReconnectWatchdogPolicy.shouldArmWatchdog(
                usesReconnectWatchdog: false,
                isAutoconnect: true,
                expectingDeliberateCancel: false
            )
        )
        XCTAssertFalse(
            ReconnectWatchdogPolicy.shouldArmWatchdog(
                usesReconnectWatchdog: true,
                isAutoconnect: true,
                expectingDeliberateCancel: true
            )
        )
    }

    func testReconnectWatchdogPolicyExplicitConnectDuringSystemReconnect() {
        XCTAssertTrue(
            ReconnectWatchdogPolicy.shouldSkipExplicitConnect(isReconnecting: true)
        )
        XCTAssertFalse(
            ReconnectWatchdogPolicy.shouldSkipExplicitConnect(isReconnecting: false)
        )
    }

    func testReconnectWatchdogPolicySilentDropRecovery() {
        XCTAssertTrue(
            ReconnectWatchdogPolicy.shouldRecoverFromSilentDrop(
                peripheralState: 0,
                sessionName: "Get pod status",
                isAutoconnect: true,
                discoveryModeEnabled: false
            )
        )
        XCTAssertFalse(
            ReconnectWatchdogPolicy.shouldRecoverFromSilentDrop(
                peripheralState: 0,
                sessionName: "Deactivate pod",
                isAutoconnect: true,
                discoveryModeEnabled: false
            )
        )
        XCTAssertFalse(
            ReconnectWatchdogPolicy.shouldRecoverFromSilentDrop(
                peripheralState: 2,
                sessionName: "Get pod status",
                isAutoconnect: true,
                discoveryModeEnabled: false
            )
        )
        XCTAssertFalse(
            ReconnectWatchdogPolicy.shouldRecoverFromSilentDrop(
                peripheralState: 0,
                sessionName: "Enact Temp Basal",
                isAutoconnect: false,
                discoveryModeEnabled: false
            )
        )
    }

    /// Field validation (Addendum A §8): A/B test `.justInTimeReconnectReset` vs `.justInTimeSystemAutoReconnect`
    /// on iPhone 16/17e + InPlay pod. Target >= 90% reconnect within 2 watchdog cycles before changing
    /// `PodKeepAlive.defaultJustInTimeMode`.
    func testDefaultJustInTimeModeExcludesReconnectResetUntilValidated() {
        let defaultMode = PodKeepAlive.defaultJustInTimeMode
        XCTAssertNotEqual(defaultMode, .justInTimeReconnectReset)
        XCTAssertNotEqual(defaultMode, .justInTimeReconnectResetV2)
        XCTAssertNotEqual(defaultMode, .justInTimeReconnectResetV3)
        if #available(iOS 17.0, *) {
            XCTAssertEqual(defaultMode, .justInTimeSystemAutoReconnect)
        } else {
            XCTAssertEqual(defaultMode, .justInTime)
        }
    }

    func testConnectionDiagnosticsDefaultsOnForJitModes() {
        UserDefaults.standard.removeObject(forKey: ConnectionDiagnosticsLogger.enabledUserDefaultsKey)
        Storage.shared.podKeepAlive.value = .justInTimeReconnectResetV2
        XCTAssertTrue(ConnectionDiagnosticsLogger.isEnabled)

        UserDefaults.standard.removeObject(forKey: ConnectionDiagnosticsLogger.enabledUserDefaultsKey)
        Storage.shared.podKeepAlive.value = .justInTimeReconnectReset
        XCTAssertTrue(ConnectionDiagnosticsLogger.isEnabled)

        UserDefaults.standard.removeObject(forKey: ConnectionDiagnosticsLogger.enabledUserDefaultsKey)
        Storage.shared.podKeepAlive.value = .disabled
        XCTAssertFalse(ConnectionDiagnosticsLogger.isEnabled)
    }

    func testConnectionDiagnosticsExplicitPreference() {
        ConnectionDiagnosticsLogger.isEnabled = false
        XCTAssertTrue(ConnectionDiagnosticsLogger.hasExplicitUserPreference)
        XCTAssertFalse(ConnectionDiagnosticsLogger.isEnabled)
        UserDefaults.standard.removeObject(forKey: ConnectionDiagnosticsLogger.enabledUserDefaultsKey)
    }

    func testLegacyModesDoNotUseJitOrAutoReconnect() {
        XCTAssertFalse(PodKeepAlive.disabled.usesJustInTimePolicy)
        XCTAssertFalse(PodKeepAlive.whenOpen.usesJustInTimePolicy)
        XCTAssertFalse(PodKeepAlive.silentTune.usesJustInTimePolicy)
        XCTAssertFalse(PodKeepAlive.rileyLink.usesJustInTimePolicy)
        XCTAssertFalse(PodKeepAlive.silentTune.usesSystemAutoReconnect)
    }
}
