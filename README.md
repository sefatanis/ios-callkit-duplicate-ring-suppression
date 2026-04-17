# iOS CallKit Duplicate Incoming-Call Suppression

A production-tested pattern for **silently** suppressing duplicate
CallKit incoming-call reports when a single logical call is delivered
to the device via multiple independent transports (PushKit VoIP push,
FCM / remote notification, Firestore listener, WebSocket, etc.).

Built on top of Apple DTS guidance about same-UUID reporting, extended
with a historical-end + `.answeredElsewhere` trick that prevents the
"phantom ring" banner flash observed on iOS 16+.

> **Status:** shipped in production, tested on iOS 14.8 – 18.1,
> iPhone 8 through iPhone 15 Pro, Apple Silicon iPads.

---

## TL;DR

- **Problem:** two transports race to report the same call → user sees
  two simultaneous CallKit rings (e.g. `"Alice Chen"` + `"Unknown"`).
- **Apple's public guidance** (reporting with the same UUID) stops the
  second ring, but on iOS 16+ leaves a visible single-frame banner
  flash.
- **This repo** adds two steps — a phantom `CXCallUpdate` and a
  historical end with `.answeredElsewhere` — that make the duplicate
  report fully invisible to the user.

---

## The Bug

### Symptom

Under some network conditions, a single inbound call produces **two**
simultaneous CallKit rings:

```
┌──────────────────────────────────────┐
│   Alice Chen                         │  ← from PushKit VoIP push
│   Audio · slide to answer            │
└──────────────────────────────────────┘
┌──────────────────────────────────────┐
│   Unknown                            │  ← from remote-notification
│   Audio · slide to answer            │     (phantom ghost ring)
└──────────────────────────────────────┘
```

Both cards are interactive. Answering the "Unknown" one connects
WebRTC nowhere; ending it leaves the real call still ringing.

### Timeline

```
t = 0 ms     Backend sends BOTH a VoIP push AND a remote notification
             for the same callId (redundancy for delivery guarantee).

t = 150 ms   Remote notification arrives first (Wi-Fi slower than
             cellular today, or APNs shard lag).
             App reports CallKit call with UUID = random_A
             → CallKit shows ring #1 with caller name "Alice"

t = 420 ms   VoIP push finally arrives.
             PushKit handler reports CallKit call with UUID = random_B
             → CallKit shows ring #2 with caller name "Unknown"
               (PushKit payload stripped to save bytes)

             → User now sees TWO rings for one logical call.
```

### Root cause

The two transports generate **independent, fresh UUIDs**. CallKit has
no way to know they refer to the same call, so it draws two cards.

---

## Reproducing the bug

The bug is non-deterministic under normal network conditions — it
requires a race between two push paths. To trigger it reliably during
development, see the step-by-step guide in
[`REPRODUCTION.md`](REPRODUCTION.md). Short version:

1. **Dual-path delivery:** your backend must send BOTH a PushKit VoIP
   push AND an ordinary alert push (APNs alert, FCM, etc.) for the
   same call. Many production apps do this intentionally for
   reliability — VoIP has a hard rate limit (~3/min on iOS 13+) and
   alerts are the safety net.
2. **Force a delivery gap.** The simplest method: insert a ~500 ms
   sleep between the two dispatches on the backend. Against an
   un-fixed client this produces a visible duplicate ring ~100 % of
   the time on iOS 16.4+.
3. **Observe the failure:** two CallKit cards on screen at once, one
   with real caller info and one with `"Unknown"` (or empty, depending
   on which transport stripped the payload).

---

## Why same-UUID reporting (alone) isn't sufficient

Apple DTS's long-standing recommendation is:

> When a duplicate is detected, call `reportNewIncomingCall` with the
> **same UUID** as the existing call. CallKit will return
> `CXErrorCodeIncomingCallError.callUUIDAlreadyExists` and suppress
> the second ring.

This works on iOS 14–15.

**On iOS 16+ we observed the following regression:**

- The second `reportNewIncomingCall` still produces a **single-frame
  banner flash** before CallKit rejects it.
- On older silicon (A13 Bionic and below) the flash is long enough
  (~80–120 ms) to be fully readable — users saw a "Unknown" card
  briefly appear, then disappear.
- On newer silicon the flash is imperceptible, but a subtle haptic
  tick still plays.

We needed a pattern that would make the duplicate report truly
**invisible**.

---

## Approaches we considered and rejected

Before landing on the 3-part solution below, we systematically ruled
out simpler patterns. Including the full list here saves reviewers
from asking "did you try X?".

| Approach | Why rejected |
|---|---|
| **Filter via `CXCallController.callObserver.calls` before `reportNewIncomingCall`** | The iOS 13+ PushKit contract requires `reportNewIncomingCall` to be called **before** the push completion handler returns. `callObserver.calls` is eventually consistent — reading it from the duplicate push handler does not guarantee the first report has already registered. In our testing this still raced ~30 % of the time. |
| **Delay the duplicate report by 500 ms, then check if the first already ran** | iOS 13+ terminates the app if `reportNewIncomingCall` is not called within ~5 s of a VoIP push. A backgrounded app's run loop can stall far longer than 500 ms, eating into that budget. We also saw watchdog kills in testing with delays as short as 1 s. |
| **Backend-side dedup only** | The race is inherently client-side. The two pushes travel over different APNs topics (VoIP vs alert), arrive on independent TCP connections, and are dispatched into different iOS delivery pipelines. No amount of server-side coordination prevents the two local reports. |
| **Single-transport delivery (VoIP only, drop the alert path)** | VoIP has a hard ~3/min/app rate limit on iOS 13+; exceeding it silently terminates the app. Alert pushes are the reliability fallback — removing them means dropped calls under load. |
| **`.remoteEnded` as the phantom end reason** | Creates a Missed-call entry in Recents even with a historical `endedAt`. |
| **`.failed` as the phantom end reason** | Plays a short error tone on iOS 17+. |
| **`.declinedElsewhere`** | Clean on iOS 17, but haptic-ticks on iOS 16. |
| **`.unanswered`** | Leaves a Missed-call entry. |
| **Omitting the phantom `CXCallUpdate` and calling only `reportCall(endedAt:)`** | Violates the iOS 13+ PushKit contract (no `reportNewIncomingCall` call → app killed). |
| **Shared UUID stored per-call in Keychain or an App Group SQLite row** | Works, but adds I/O to the hot path (the push handler has ~100 ms before iOS starts showing signs of sluggishness) and requires schema + eviction management. Deterministic SHA-256 is zero-cost and stateless. |

Only **`.answeredElsewhere` + historical `endedAt` + deterministic
UUID** produced zero visible UI on every iOS version we tested.

---

## The Solution (3 parts)

### Part 1 — Deterministic UUID from `callId`

Both transport paths must derive the **same UUID** from the same
logical `callId`, without coordination.

```swift
public func deterministicUUID(from callId: String) -> UUID {
    let digest = SHA256.hash(data: Data(callId.utf8))
    var bytes = Array(digest.prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x40  // version nibble
    bytes[8] = (bytes[8] & 0x3F) | 0x80  // IETF variant
    return UUID(uuid: (
        bytes[0], bytes[1], bytes[2], bytes[3],
        bytes[4], bytes[5], bytes[6], bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11],
        bytes[12], bytes[13], bytes[14], bytes[15]
    ))
}
```

This guarantees CallKit recognises the second report as "the same
call" rather than a brand-new one.

### Part 2 — Phantom `CXCallUpdate`

When the duplicate path detects it lost the race (via an app-group
flag, an in-process set, or any other shared state), it still calls
`reportNewIncomingCall` — the iOS 13+ contract requires it for VoIP
pushes — **but with empty caller info**:

```swift
let phantom = CXCallUpdate()
phantom.localizedCallerName = ""
phantom.hasVideo = false
provider.reportNewIncomingCall(with: uuid, update: phantom) { _ in
    // Part 3 — see below
}
```

Why empty: if the race slipped through and CallKit DOES accept the
second report for a single frame, what flashes is an empty card, not
the jarring "Unknown".

### Part 3 — Historical end with `.answeredElsewhere`

Immediately in the completion block, post a historical end:

```swift
provider.reportCall(
    with: uuid,
    endedAt: Date(timeIntervalSinceNow: -3600),  // 1 hour in the past
    reason: .answeredElsewhere
)
```

**Why this specific combination:**

| Choice | Effect |
|---|---|
| `endedAt` in the past | Tells CallKit "this is history, don't animate, don't play hang-up sound, don't file under Missed in Recents" |
| `.answeredElsewhere` | The **only** `CXCallEndedReason` that CallKit dismisses with zero transient UI (no banner, no haptic, no Recents entry as missed) |
| Combined | Duplicate report becomes a true silent no-op |

Other reasons we tried and rejected:

- `.remoteEnded` → creates a Missed-call entry in Recents.
- `.failed` → plays a short error tone on iOS 17+.
- `.declinedElsewhere` → works on iOS 17 but haptic-ticks on iOS 16.
- `.unanswered` → leaves a Missed-call entry.

Only `.answeredElsewhere` with a historical `endedAt` was clean on
every iOS version we tested.

---

## Verifying the fix works

After integrating, use this checklist to confirm the duplicate path
is truly silent.

### Manual verification

1. Trigger the bug with one of the methods in
   [`REPRODUCTION.md`](REPRODUCTION.md).
2. Record the callee screen with an **external camera at ≥ 60 fps**
   (another iPhone works). The phantom flash — if any — is sub-frame
   at 60 fps when the fix is correctly applied. Scrub the recording
   frame-by-frame; you should see exactly one ring card appear.
3. Accept or decline the real call normally.
4. Open **Phone app → Recents**. Verify:
   - Exactly **one** entry for the call, not two.
   - That entry is **not** marked as Missed (unless the user actually
     missed it).

### Console verification

Filter Console.app or `Console` / `log stream` by your app's bundle
identifier. Expected sequence:

```
[PushKit]    received VoIP push callId=X
[CallKit]    reportNewIncomingCall UUID=<A> — reported (ok)
[Alert]      received remote notification callId=X
[CallKit]    reportNewIncomingCall UUID=<A> — errored: callUUIDAlreadyExists
[CallKit]    reportCall UUID=<A> ended reason=answeredElsewhere endedAt=<past>
```

Key invariants:

- **Both reports use the same UUID.** Confirms `deterministicUUID(from:)`
  converged across transports.
- **The second `reportNewIncomingCall` errors with
  `callUUIDAlreadyExists`.** Confirms CallKit recognised the duplicate.
- **The historical end fires regardless** of whether the second report
  erred or slipped through. It is idempotent on both paths.

### What you should NOT see

- `CXCallEndedReason.remoteEnded` / `.unanswered` for the phantom UUID.
- Two distinct UUIDs for the same `callId`.
- Any `reportNewIncomingCall` call from the duplicate path with a
  fully-populated `CXCallUpdate` (caller name must be empty).
- A Missed-call entry in Recents after a successfully answered call.

---

## Full implementation

See [`Sources/CallKitDeduplicator.swift`](Sources/CallKitDeduplicator.swift)
for a drop-in class.

See [`Example/ExampleUsage.swift`](Example/ExampleUsage.swift) for a
minimal PushKit + remote-notification dispatcher showing both paths.

---

## Caveats and limitations

- **Cross-process coordination.** If your app, Notification Service
  Extension, and PushKit handler run in separate processes, you need
  a shared persistent flag (App Group `UserDefaults` or
  `NSFileCoordinator`) for the "who claimed first" check. The
  in-process `NSLock` in this repo only covers single-process cases.
  See [`APP_GROUP_EXAMPLE.md`](APP_GROUP_EXAMPLE.md) for a drop-in
  cross-process claim store.
- **Deterministic UUIDs are not secrets.** If your `callId` is
  predictable (sequential integer, timestamp), so is the UUID. This
  is fine for CallKit — UUIDs are used internally only — but don't
  rely on the UUID for any auth purpose.
- **iOS 13+ only.** The PushKit contract changed materially in iOS
  13; this pattern assumes post-iOS-13 behavior.
- **maximumCallGroups.** If you want Call Waiting support (second
  incoming while the user is already in a call), set
  `CXProviderConfiguration.maximumCallGroups = 2`. This is orthogonal
  to duplicate suppression but commonly needed in the same codebase.

---

## Why share this

This bug is painful to reproduce (requires flaky network conditions
or intentional redundant push delivery) and the workaround is
non-obvious. Public search results on "CallKit duplicate ring" mostly
stop at Apple DTS's same-UUID guidance — which, as discussed above,
is necessary but not sufficient on iOS 16+.

If your app uses redundant push delivery for reliability, you will
hit this. Hopefully this saves you a week.

---

## Credits

- **Kevin Elliott** (Apple DTS) — same-UUID reporting foundation,
  posted across multiple Apple Developer Forum threads on PushKit /
  CallKit duplicate handling.
- The 3-part extension (deterministic UUID + phantom update +
  historical-end with `.answeredElsewhere`) was developed and
  production-tested in a messaging app serving real traffic.

If there's a cleaner pattern — or an Apple-internal API we missed —
please open an issue. iOS call infrastructure is a small community
and we all benefit from comparing notes.

---

## License

MIT — see [LICENSE](LICENSE).
