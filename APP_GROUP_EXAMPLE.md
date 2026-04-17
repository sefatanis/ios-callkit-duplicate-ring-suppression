# Cross-Process Coordination with App Groups

The `CallKitDeduplicator` shipped in this repo uses an in-process
`NSLock` to track which `callId`s have been claimed. This is
sufficient when **all** your push paths run in a single process.

In practice, a reliable iOS call delivery pipeline usually spans
three processes:

| Process | What it does |
|---|---|
| **Main app** | Receives VoIP pushes (PushKit runs in-process) and Firestore/WebSocket events when active or recently backgrounded. |
| **Notification Service Extension (NSE)** | Processes encrypted alert pushes when the main app is suspended. Can report CallKit calls directly. |
| **PushKit handler** | Runs inside the main app process, but can wake the app from a fully-suspended state. |

Memory is **not** shared across these processes. If each independently
calls `claim(callId:)` on its own in-process deduplicator, both will
see "first report" → both will call `reportNewIncomingCall` with real
caller info → duplicate ring.

This document shows how to replace the in-process claim with a shared
store backed by App Group `UserDefaults`.

---

## Step 1 — Enable an App Group

1. In Xcode, select the **main app target** → Signing & Capabilities
   → `+ Capability` → **App Groups** → add group identifier
   (convention: `group.com.yourcompany.yourapp.calls`).
2. Repeat for the **Notification Service Extension target** using the
   **same** identifier.
3. Regenerate provisioning profiles if using manual signing.

---

## Step 2 — Shared claim store

Drop this file into a location accessible to **both** the main app
target and the NSE target (e.g. a shared Swift package or a file
added to both target memberships).

```swift
import Foundation

/// Atomic "who claimed this callId first" store backed by the App
/// Group's `UserDefaults`. Safe to call from any process sharing the
/// same App Group identifier.
///
/// `UserDefaults` on app-group suites guarantees per-key write
/// atomicity (kCFPreferencesAnyHost), which is sufficient for a
/// single-writer-per-key pattern. For the claim semantic we need
/// read-modify-write atomicity, so we gate the block with
/// `NSFileCoordinator`.
public final class SharedCallClaimStore {

    private let suiteName: String
    private let fileURL: URL
    private let maxEntries: Int

    public init(
        appGroupId: String,
        maxEntries: Int = 64
    ) {
        self.suiteName = appGroupId
        self.maxEntries = maxEntries

        // A zero-byte sentinel file in the shared container, used
        // only as the coordination target for NSFileCoordinator.
        let containerURL = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupId)!
        self.fileURL = containerURL.appendingPathComponent(
            "SharedCallClaimStore.lock"
        )

        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
    }

    /// Atomically claims `callId` across ALL processes sharing the
    /// App Group. Returns `true` to exactly one caller; every other
    /// caller for the same `callId` gets `false`.
    @discardableResult
    public func claim(callId: String) -> Bool {
        var claimed = false
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?

        coordinator.coordinate(
            writingItemAt: fileURL,
            options: [],
            error: &coordinatorError
        ) { _ in
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                // Misconfigured App Group — fail open so the user at
                // least gets one ring (may flash twice, but never silent).
                claimed = true
                return
            }

            let key = "SharedCallClaimStore.handled"
            var handled = defaults.array(forKey: key) as? [String] ?? []

            if handled.contains(callId) {
                claimed = false
                return
            }

            handled.append(callId)
            if handled.count > maxEntries {
                handled.removeFirst(handled.count - maxEntries)
            }
            defaults.set(handled, forKey: key)
            claimed = true
        }

        return claimed
    }

    /// Optional: clear the claim set. Call at cold launch if you
    /// prefer session-scoped dedup (sufficient when duplicates only
    /// arrive within a push's ~30 s delivery window).
    public func reset() {
        UserDefaults(suiteName: suiteName)?
            .removeObject(forKey: "SharedCallClaimStore.handled")
    }
}
```

---

## Step 3 — Wire it into both processes

### Main app process (PushKit + Firestore/WebSocket)

```swift
let shared = SharedCallClaimStore(
    appGroupId: "group.com.yourcompany.yourapp.calls"
)
let dedup = CallKitDeduplicator(provider: provider)

func handlePushKit(payload: PKPushPayload) {
    guard let callId = payload.dictionaryPayload["callId"] as? String else {
        return
    }

    if shared.claim(callId: callId) {
        let uuid = deterministicUUID(from: callId)
        provider.reportNewIncomingCall(with: uuid, update: buildRealUpdate(payload))
    } else {
        dedup.suppressDuplicate(callId: callId)
    }
}
```

### Notification Service Extension

```swift
import UserNotifications
import CallKit

final class NotificationService: UNNotificationServiceExtension {

    private let shared = SharedCallClaimStore(
        appGroupId: "group.com.yourcompany.yourapp.calls"
    )

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let userInfo = request.content.userInfo
        guard let callId = userInfo["callId"] as? String,
              (userInfo["type"] as? String) == "call.invite" else {
            contentHandler(request.content)
            return
        }

        if shared.claim(callId: callId) {
            // NSE-side CallKit reporting is non-trivial (requires
            // a separate CXProvider instance in the extension). For
            // most apps the main app path is sufficient and the NSE
            // just modifies the notification content.
            //
            // If the NSE MUST report directly: instantiate a
            // CXProvider here, derive the deterministic UUID, and
            // call reportNewIncomingCall.
        }
        // If we didn't claim, the main app did — nothing to do here.

        contentHandler(request.content)
    }
}
```

---

## Step 4 — Purging old entries

Long-lived `handled` arrays in `UserDefaults` grow unboundedly if
`maxEntries` is too permissive or purge is not wired. Two patterns:

### TTL-based (recommended)

Store `[callId: timestamp]` as a dictionary instead of a flat array.
On each read, drop entries older than ~10 minutes.

```swift
// Modify SharedCallClaimStore to use a [String: TimeInterval] value
// under the same key, filtered by now - 600.0 on read.
```

### Session-scoped (simpler)

Call `shared.reset()` on every cold launch of the main app. This is
sufficient if duplicates only arrive within a push's ~30 s delivery
window, which covers the vast majority of real-world races.

```swift
// In AppDelegate.application(_:didFinishLaunchingWithOptions:)
SharedCallClaimStore(appGroupId: "...").reset()
```

---

## Step 5 — Verification

Use [`REPRODUCTION.md`](REPRODUCTION.md) Method 1 (backend-synthesised
delay) but ensure **both** pushes traverse different processes:

- **VoIP push** → delivered to PushKit in the main app process.
- **Alert push** with `mutable-content: 1` → delivered to the NSE
  process.

Without the shared store, each process will claim independently and
the user will see two rings. With the shared store, exactly one
process reports the real call; the other silently suppresses (or in
the NSE's case, does nothing — the main app handles it).

---

## Gotchas

- **`UserDefaults(suiteName:)` returns `nil` if the App Group is
  misconfigured.** The code above falls back to `claimed = true` in
  that case — fail open is strictly better than silent call loss.
  Watch for this in your crash logs during initial rollout.
- **NSFileCoordinator can block for up to 3 s** if another process
  holds an outstanding coordinated operation. In practice this is
  fine for call dedup (we have a ~5 s budget in the PushKit handler),
  but do not use this pattern inside the UI main thread for latency-
  sensitive operations.
- **The claim store does not survive device reboot if you use
  `.reset()`-on-launch.** This is by design — post-reboot there are
  no "in flight" pushes to dedupe against.
