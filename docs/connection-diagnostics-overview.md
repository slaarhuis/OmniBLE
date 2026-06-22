# OmniBLE Pod Connection — Change Overview

**Context:** iAPS + **InPlay BLE (Atlas) DASH** pods. Core problem: the Bluetooth link goes stale or drops **without** a `didDisconnect` callback, so loops and boluses fail with “Pod not connected” even when the UI sometimes still shows connected.

**Recommended field-test config:** **Just In Time + Reconnect Reset** (tier 7), connection diagnostics ON.

---

## 1. Pod Keep Alive modes (7 total)

| # | Mode | Purpose |
|---|------|---------|
| 1 | Disabled | Nominal — pod disconnects ~3 min after last exchange |
| 2 | When Open | Foreground-only keep-alive |
| 3 | **Silent Tune** | Original approach — background silent audio + periodic status |
| 4 | RileyLink | BLE heartbeat via RileyLink device |
| 5 | **Just In Time** | Minimal pings timed to next loop cycle (~170s) |
| 6 | **JIT + Auto-Reconnect** | Tier 5 + iOS 17+ system BLE auto-reconnect |
| 7 | **JIT + Reconnect Reset** | Tier 6 + watchdog that cancels stuck reconnects and retries |

**Policy engine:** `PodKeepAlivePolicy.swift` — idle timeout (180s), guard interval (10s), loop cycle (270s), lapse logic, reconnect watchdog backoff (15s / 30s / 60s).

**Default:** Tier 7 is **not** the global default until field data shows ≥90% reconnect within 2 watchdog cycles.

**Files:** `PodKeepAliveView.swift`, `PodKeepAlivePolicy.swift`, `PodKeepAlivePolicyTests.swift`

---

## 2. Connection diagnostics (JSONL)

**New:** `OmniBLE/Common/ConnectionDiagnosticsLogger.swift`

- Daily-rotating JSONL: `connection_log.txt` + `connection_log_prev.txt`
- Session IDs for disconnect/reconnect episodes
- **Default ON** for JIT modes (unless user explicitly toggles off)

### Layers and example events

| Layer | Events |
|-------|--------|
| `omnible_ble` | `connect`, `connected`, `disconnect`, `silent_disconnect_detected`, `reconnect_explicit`, `watchdog_arm` / `watchdog_cycle` / `watchdog_disarm`, `force_reconnect` |
| `omnible_keepalive` | `ping_sent`, `ping_skipped`, `connect_bootstrap`, `timer_scheduled`, `last_exchange_update` |
| `omnible_comms` | `session_start` / `session_end`, `pod_not_connected`, `session_established` |
| `iaps_loop` | `pump_sync_start` / `pump_sync_end`, `loop_start` / `loop_end`, `enact_temp_basal_fail`, delivery uncertainty |

### Export

- Pod Keep Alive → Connection diagnostics → Share
- OmniBLE pump settings → Share connection log
- Settings → Share logs zip (includes connection logs)

---

## 3. BLE reconnect infrastructure

**`BluetoothManager.swift`**

- iOS 17+ system auto-reconnect for autoconnect pods
- Extended disconnect delegate (iOS 15.1+)
- **`ReconnectWatchdog`** — deliberate cancel + reconnect on schedule when link is stuck
- **`handleSilentPodNotConnected()`** — on `pod_not_connected` with `peripheralState == 0` (disconnected), autoconnect, not “Deactivate pod”:
  - `silent_disconnect_detected`
  - `watchdog_arm`
  - `reconnect_explicit` (15s debounce)
- Disconnect logged even when pod not in `autoConnectIDs`
- **`forceReconnect()`** — user-initiated (see §7)

**`PodComms.swift`**

- Richer `pod_not_connected` fields: `peripheralState`, `cbState`, `hasManager`, `isAutoconnect`
- Wires silent-drop handler after logging failure
- `session_established` / `session_establishment_failed` in `completeConfiguration`
- V3: `performDeepStackReset()` — Tier-2 recovery when bootstrap link reset fails

**V3 recovery ladder (Reconnect Reset V3 only):**

| Tier | Event | Action |
|------|-------|--------|
| — | `outage_recovery_mode_entered` / `exited` | Stale exchange (≥180s) + watchdog armed — patient vs phantom recovery paths |
| — | `outage_recovery_override` | During outage mode, bypass `post_connect_cooldown`, `post_exchange_grace`, `connect_churn` |
| — | `connect_bootstrap_exhausted` (`action: patient_watchdog`) | ps=0 during outage — watchdog only, no bootstrap link reset |
| 1 | `connect_bootstrap_exhausted` (`action: bootstrap_link_reset`) | Phantom link only — cancel + peripheral refresh + reconnect |
| — | `phantom_connected_pod_not_connected` | ps=2 comms fail during outage — cancel + refresh |
| 2 | `deep_stack_reset` (after 2+ escalations without session, 30s check during outage) | Full map wipe, drain comms queues, nil PodComms manager, settle + reconnect |
| — | `outage_foreground_force_reconnect` | One auto force-reconnect when app foregrounds during outage |

Diagnostics: `link_reset_without_session` (with `reason`: `stuck_connecting_escalation` or `bootstrap_link_reset`), `deep_stack_reset_scheduled`, `deep_stack_reset`, `deep_stack_reset_skipped`.

---

## 4. Connect bootstrap

**`bootstrapPodKeepAliveOnConnect()`** — called from `omnipodPeripheralDidConnect`

- On BLE connect: reschedule JIT timer; fetch status if exchange is missing or stale (≥170s)
- Logs `connect_bootstrap` with `exchangeAgeSec`, `needsStatusFetch`
- **`reschedulePodKeepAlive()`** no longer bails on `distantPast` last exchange

**Bootstrap bypass fix:** Connect-bootstrap status fetch **bypasses** JIT `ping_skipped` when exchange is stale (`bypassForConnectBootstrap` / `refresh(bypassJITPolicy: true)`). Without this, a stale exchange (e.g. 5000s) caused `refresh()` to skip the status fetch — exactly when it was needed most.

---

## 5. Keep-alive timing fix

**`MessageTransport.swift`** — `gotPodResponse()` is now called after a successful pod message receive (previously never wired → `last_exchange_update` and JIT scheduling were wrong).

**`gotPodResponse()`** in `PodKeepAliveView.swift` updates `lastUpdateTime` and reschedules the keep-alive timer.

---

## 6. iAPS loop instrumentation

**`FreeAPS/Sources/APS/DeviceDataManager.swift`**

- `pump_sync_end` fix — logs `lastSyncAgeSec`, `lastSyncAdvanced`, `durationMs` (was treating `lastSync` as an error)

**`FreeAPS/Sources/APS/APSManager.swift`**

- Loop start/end, enact failures, delivery uncertainty events

**`FreeAPS/Sources/Modules/Settings/SettingsStateModel.swift`**

- Connection logs included in Share logs zip

---

## 7. User-facing controls

| Control | Location | Behavior |
|---------|----------|----------|
| Connection diagnostics toggle | Pod Keep Alive | Default ON for JIT |
| Share connection log | Pod Keep Alive + OmniBLE settings | |
| **Refresh pod comms** (formerly “Force reconnect”) | Pod Keep Alive + OmniBLE settings | See below |

### Refresh pod comms

- **Connected** → status refresh only (no BLE cancel); logs `action: status_refresh`
- **Connecting** → skipped (`force_reconnect_skipped: already_connecting`)
- **Disconnected** → full reconnect + bootstrap status fetch

Renamed because canceling a live link (`peripheralState == 2`) could trigger a reconnect storm: handlers fire repeatedly but comms never restore until `session_established` and a successful status fetch.

---

## 8. Field test summary (Jun 2026 logs)

| Phase | Result |
|-------|--------|
| Overnight on tier 7 | **100% loops**, JIT pings ~170s |
| New pod, mid-morning | **~4h stable** |
| Silent drop (pre-handler build) | ~19 min stuck, manual recovery |
| Force Reconnect while connected | ~90 min loop blackout; exposed bootstrap skip bug |
| Unprompted silent drop | Handler fired correctly |
| Recovery after long outage | `session_established` + status fetch → loop OK |

**Log tip:** Ignore `Deactivate pod` `pod_not_connected` events during pod changes. Filter **operational** failures (`Get pod status`, `Enact Temp Basal`, `Bolus`) for connection analysis.

**Note:** Log timestamps may be offset from local time (e.g. 2h behind). Adjust when correlating with real-world events.

---

## 9. Not implemented yet

- Make **Reconnect Reset** the default for InPlay pairing (pending validation)
- Mode-switch bootstrap (bypass `ping_skipped` on tier change with stale exchange)
- Deactivate-pod guard when `peripheralState != connected` (stop retry spam)
- Don’t start loop enact while `peripheralState == 1` (connecting)
- Debounce overlapping recovery (watchdog + manual refresh)

---

## 10. Testing with another pod

Compare pods by logging **pod UUID** in each export. Metrics to compare:

- Silent drop frequency (`silent_disconnect_detected` per hour)
- Time from silent drop → `connected` → `session_established`
- `lastSyncAgeSec` after reconnect
- Loop success % (excluding deactivate noise)

Use the same settings (tier 7, diagnostics ON) for a fair comparison.

---

## 11. Key files

| Area | Path |
|------|------|
| Diagnostics logger | `OmniBLE/Common/ConnectionDiagnosticsLogger.swift` |
| Keep-alive UI + policy | `OmniBLE/OmniBLE/PumpManagerUI/Views/PodKeepAliveView.swift` |
| Keep-alive policy | `OmniBLE/OmniBLE/PumpManager/PodKeepAlivePolicy.swift` |
| BLE / watchdog | `OmniBLE/OmniBLE/Bluetooth/BluetoothManager.swift` |
| Comms | `OmniBLE/OmniBLE/PumpManager/PodComms.swift` |
| Pump manager | `OmniBLE/OmniBLE/PumpManager/OmniBLEPumpManager.swift` |
| Settings UI | `OmniBLE/OmniBLE/PumpManagerUI/Views/OmniBLESettingsView.swift` |
| Settings view model | `OmniBLE/OmniBLE/PumpManagerUI/ViewModels/OmniBLESettingsViewModel.swift` |
| Message transport | `OmniBLE/OmniBLE/PumpManager/MessageTransport.swift` |
| iAPS loop logging | `FreeAPS/Sources/APS/DeviceDataManager.swift`, `APSManager.swift` |
| Share logs zip | `FreeAPS/Sources/Modules/Settings/SettingsStateModel.swift` |
| Tests | `OmniBLE/OmniBLETests/PodKeepAlivePolicyTests.swift` |

---

## 12. Log review checklist

When reviewing a new export, check:

1. **Overnight stability** — loop success % per hour
2. **Silent drops** — `silent_disconnect_detected` → `reconnect_explicit` → `connected` → `session_established` timing
3. **Bootstrap fix** — `ping_sent` with `reason: connect_bootstrap` (not `ping_skipped` / `jit_policy`) when exchange is stale after reconnect
4. **Refresh pod comms** — `action: status_refresh` when connected (no watchdog cancel storm)
5. **Pod UUID** — same patterns on different hardware or different behavior per pod

---

## 13. vs. original Silent Tune

| | Silent Tune | JIT + Reconnect Reset + diagnostics |
|---|-------------|-------------------------------------|
| Stable link | Opaque | Demonstrated multi-hour / overnight stability in field logs |
| Silent drop (no `disconnect`) | No targeted handling | Detected + auto-reconnect |
| Recovery | Manual / restart | Watchdog, explicit reconnect, bootstrap status fetch |
| Visibility | Minimal | JSONL connection log |
| Background cost | Silent audio, battery | JIT pings when needed (~170s) |

Silent Tune is a workaround to keep the app alive. The current approach is a **policy + recovery system** aimed at the InPlay failure mode: CoreBluetooth reports connected while pod message exchange is dead.
