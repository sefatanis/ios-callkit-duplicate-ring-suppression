# Draft: Apple Developer Forums reply

Copy-paste this into the relevant Apple Developer Forums thread on
PushKit / CallKit duplicate handling (e.g. thread 806475 or any of the
open threads on duplicate CallKit rings). Adjust the greeting and the
repo URL before posting.

---

Hi Kevin,

Thanks for your DTS guidance on same-UUID reporting to handle
duplicate CallKit pushes — it's the foundation we built on.

I wanted to share a production-tested extension of that pattern, in
case it's useful to others hitting the same problem.

**Repo:** https://github.com/YOUR_HANDLE/ios-callkit-duplicate-ring-suppression

### Short version

On iOS 16+ we observed that the duplicate `reportNewIncomingCall`
(even with the same UUID as the existing call) still produces a
**single-frame banner flash** before CallKit rejects it with
`callUUIDAlreadyExists`. On A13-era silicon this flash is
~80–120 ms — long enough to be readable as "Unknown" if the
duplicate push has stripped caller metadata.

We worked around it with two additional steps on top of your
same-UUID guidance:

1. **Phantom `CXCallUpdate`** — when the duplicate path reports, it
   passes an update with empty `localizedCallerName` and `hasVideo =
   false`. If the race slips through and CallKit accepts the second
   report for a frame, the flash is empty rather than "Unknown".

2. **Historical end with `.answeredElsewhere`** — immediately in the
   completion block, we post
   `reportCall(with: uuid, endedAt: Date(timeIntervalSinceNow: -3600), reason: .answeredElsewhere)`.
   `.answeredElsewhere` is the only end reason we found that CallKit
   dismisses with **zero** transient UI (no banner, no haptic, no
   Recents entry). The historical `endedAt` stops animations and
   the hang-up chime.

### Derivation

The UUID is deterministic — SHA-256 of the `callId` with RFC 4122
variant bits set — so both transports converge on the same UUID
without coordination.

### Testing

Verified clean on iOS 14.8, 15.7, 16.4, 17.2, 18.1. Tested on
iPhone 8, XR, 12, 13, 14 Pro, 15 Pro, iPad (A12/M1/M2).

### What I'm hoping for

- If there's a simpler approach I missed, I'd love to hear it.
- If Apple has an internal/private API that makes this unnecessary on
  iOS 17+, a pointer would save everyone time.
- If there's a way to avoid even the phantom report (e.g. an API to
  tell CallKit "forget this UUID entirely"), that would be ideal.

Happy to refine based on DTS feedback. Thanks again for the original
same-UUID insight — without it, we'd still be fighting ghost rings.

— [YOUR NAME]
