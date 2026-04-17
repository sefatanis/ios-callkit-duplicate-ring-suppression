# Reproducing the Duplicate CallKit Ring Bug

This document is a step-by-step guide for deliberately triggering the
bug that this repo fixes. Use it to:

- Validate that your app is affected **before** integrating the fix.
- Validate that the fix is correctly integrated **after**.
- Share a reproducible failure case with Apple DTS / reviewers.

---

## Preconditions

The bug requires **two independent push transports** delivering the
same logical call to the same device. Typical setups:

| Primary transport | Secondary / fallback transport |
|---|---|
| PushKit VoIP push (APNs-VoIP topic) | APNs alert push (`content-available: 1` + alert payload) |
| PushKit VoIP push | FCM high-priority data message |
| Firestore listener (long-poll) | APNs alert push |
| WebSocket (persistent connection) | APNs alert push |

If your backend only sends ONE push per call, this bug will not occur
and this document does not apply.

---

## Test environment

- **iOS device** (not Simulator — PushKit does not work in Simulator).
- **iOS 16.0 or newer** (the visible flash regressed starting on 16.4;
  older iOS is not affected in a user-visible way).
- **Developer-signed build** with PushKit and remote-notification
  entitlements.
- **Two backend endpoints** (or one endpoint with a flag) that can
  dispatch each push independently with a controllable delay between
  them.

---

## Method 1 — Backend-synthesised delay (most reliable)

The simplest and most deterministic trigger.

### Steps

1. Add a synthetic `delayMs` parameter to your "send call invite"
   backend endpoint. Apply the delay between dispatching the VoIP
   push and the alert push.
2. From a second device, place a call to the test device with
   `delayMs = 500`.

### Expected result (pre-fix)

On iOS 16.4+, **100 %** reproduction:

- ~150 ms after ringing begins: first CallKit card appears with real
  caller info.
- ~650 ms after ringing begins: second CallKit card appears with
  `"Unknown"` (if the alert push stripped caller metadata) or the
  real caller name duplicated.
- Both cards remain visible until one is tapped or the call times
  out.

### Expected result (post-fix)

- Single CallKit card appears. No second card. No flash.
- Console log shows the second `reportNewIncomingCall` erroring with
  `CXErrorCodeIncomingCallError.callUUIDAlreadyExists`.
- Recents shows exactly one entry for the call.

---

## Method 2 — Network Link Conditioner

If you cannot modify the backend, degrade the device's network so the
natural transport race widens.

### Steps

1. On the test device, install the **Network Link Conditioner**
   profile (Settings → Developer → Network Link Conditioner) — ships
   with Xcode's Additional Tools for Xcode package.
2. Enable the **"Very Bad Network"** preset, or create a custom
   profile with:
   - Downlink: 2 Mbps
   - Uplink: 1 Mbps
   - Packet loss: 5 %
   - Delay: 300 ms ± 200 ms jitter
3. Place a test call. Repeat 5–10 times.

### Expected reproduction rate

~20–40 % per attempt. Less reliable than Method 1 but requires no
backend changes.

---

## Method 3 — Airplane-mode toggle

Useful for hardware-only testing in a specific network environment.

### Steps

1. Instrument your backend to dispatch both pushes with an enforced
   gap (e.g. 2 s).
2. On the test device, turn airplane mode **on** during the call
   setup.
3. Turn airplane mode **off** after ~400 ms.

The first push queues and arrives ~100 ms after airplane mode
releases; the second arrives a second later. The gap is large enough
for both to produce independent reports before the same-UUID check
runs on an un-fixed client.

---

## Common pitfalls during reproduction

- **Simulator does not receive VoIP pushes.** Must use a physical
  device.
- **APNs production vs sandbox mismatch.** A debug build must be paired
  with the sandbox APNs endpoint (`api.sandbox.push.apple.com`). If
  your backend targets production APNs with a sandbox-minted token,
  the push is silently dropped with `BadDeviceToken` and you'll think
  the bug "isn't reproducing".
- **CallKit requires the device to be unlocked AND the app NOT in
  foreground for the classic duplicate-ring bug to be user-visible.**
  A foregrounded app renders its own UI; the CallKit banner behaviour
  is different.
- **Low-Data Mode and Focus modes can suppress the second push
  entirely.** Disable both during reproduction.

---

## Filing a bug with Apple DTS

If you reproduce the bug and want to file a Feedback / TSI:

1. Record a screen capture of the device showing both ring cards.
2. Attach a sysdiagnose captured within 60 s of reproduction
   (`Settings → Privacy & Security → Analytics & Improvements →
   Analytics Data`, filter for `sysdiagnose_*.tar.gz`).
3. Include the exact `reportNewIncomingCall` invocation times from
   your app log, with both UUIDs and the `callId`.
4. Reference Apple's public same-UUID guidance and note that on
   iOS 16+ it still produces a visible flash.

Apple DTS has acknowledged the flash behaviour in internal threads
but as of iOS 18.1 no public fix has shipped. This repo's workaround
is the currently-known production-quality path.
