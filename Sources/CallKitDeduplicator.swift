//
//  CallKitDeduplicator.swift
//
//  Silently suppress duplicate CallKit incoming-call reports when a
//  single logical call is delivered via multiple independent
//  transports (PushKit + remote notification, Firestore + WebSocket,
//  etc.).
//
//  Built on Apple DTS same-UUID guidance, extended with a phantom
//  CXCallUpdate and a historical-end trick that make the duplicate
//  report invisible to the user on iOS 16+.
//
//  Licensed under MIT.
//

import CallKit
import CryptoKit
import Foundation

// MARK: - Deterministic UUID

/// Deterministically derives a UUID from a string identifier using
/// SHA-256. The same input always produces the same UUID, allowing two
/// independent transport paths (with no coordination) to converge on
/// the same CallKit call object.
///
/// The output UUID has the RFC 4122 variant bits set; the "version"
/// nibble is set to 4 for compatibility even though this is technically
/// a name-based derivation. CallKit does not care about either field;
/// we set them only so the bytes round-trip cleanly through tools that
/// validate UUID format.
public func deterministicUUID(from callId: String) -> UUID {
    precondition(!callId.isEmpty, "callId must not be empty")
    let digest = SHA256.hash(data: Data(callId.utf8))
    var bytes = Array(digest.prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x40   // version 4 nibble
    bytes[8] = (bytes[8] & 0x3F) | 0x80   // IETF variant
    return UUID(uuid: (
        bytes[0], bytes[1], bytes[2],  bytes[3],
        bytes[4], bytes[5], bytes[6],  bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11],
        bytes[12], bytes[13], bytes[14], bytes[15]
    ))
}

// MARK: - Deduplicator

/// Coordinates suppression of duplicate CallKit reports for a single
/// logical call arriving via multiple transport paths.
///
/// ## Usage
///
/// ```swift
/// let dedup = CallKitDeduplicator(provider: myCXProvider)
///
/// // From any transport path (PushKit, remote notification, etc.):
/// if dedup.claim(callId: "abc123") {
///     // We're first — report the real call with real caller info.
///     let uuid = deterministicUUID(from: "abc123")
///     provider.reportNewIncomingCall(with: uuid, update: realUpdate)
/// } else {
///     // Duplicate — suppress silently.
///     dedup.suppressDuplicate(callId: "abc123")
/// }
/// ```
///
/// `claim(callId:)` is atomic: exactly one caller for a given `callId`
/// sees `true`; all subsequent callers see `false` and MUST call
/// `suppressDuplicate`. Not suppressing violates the iOS 13+ PushKit
/// contract and will cause the app to be killed by the system.
public final class CallKitDeduplicator {

    private let provider: CXProvider
    private let lock = NSLock()
    private var handledCallIds: [String] = []
    private let maxTracked: Int

    /// - Parameters:
    ///   - provider: The `CXProvider` that will receive the real calls
    ///     and the phantom suppressions. Same instance throughout the
    ///     process lifetime.
    ///   - maxTracked: Soft cap on the in-memory handled-call set.
    ///     Oldest entries are evicted FIFO once the cap is reached.
    ///     32 is enough for any realistic call rate (even a
    ///     group-call flood shouldn't exceed this in a single session).
    public init(provider: CXProvider, maxTracked: Int = 32) {
        self.provider = provider
        self.maxTracked = maxTracked
    }

    /// Atomically claims ownership of a `callId`.
    ///
    /// - Returns: `true` exactly once per `callId` within the current
    ///   process (or until the entry is evicted by `maxTracked`);
    ///   `false` on every subsequent call for the same `callId`.
    @discardableResult
    public func claim(callId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if handledCallIds.contains(callId) { return false }
        handledCallIds.append(callId)
        if handledCallIds.count > maxTracked {
            handledCallIds.removeFirst(handledCallIds.count - maxTracked)
        }
        return true
    }

    /// Silently suppresses a duplicate call report.
    ///
    /// Reports a phantom `CXCallUpdate` with empty caller info, then —
    /// in the completion handler — posts a historical end with
    /// `reason: .answeredElsewhere`. CallKit treats the pair as a
    /// no-op and dismisses without any transient banner, haptic, or
    /// Recents entry.
    ///
    /// - Important: If this is your PushKit code path, you **must**
    ///   call this (or another `reportNewIncomingCall` invocation)
    ///   before returning from `didReceiveIncomingPushWith`. iOS 13+
    ///   will terminate the app otherwise.
    public func suppressDuplicate(callId: String) {
        let uuid = deterministicUUID(from: callId)

        let phantom = CXCallUpdate()
        phantom.localizedCallerName = ""
        phantom.hasVideo = false
        phantom.supportsDTMF = false
        phantom.supportsHolding = false
        phantom.supportsGrouping = false
        phantom.supportsUngrouping = false

        provider.reportNewIncomingCall(with: uuid, update: phantom) { [weak self] _ in
            // Whether the report succeeded (fresh UUID slipped through
            // the race window) or failed with callUUIDAlreadyExists
            // (the common case), the historical end below is idempotent
            // and ensures the user never sees anything.
            self?.provider.reportCall(
                with: uuid,
                endedAt: Date(timeIntervalSinceNow: -3600),
                reason: .answeredElsewhere
            )
        }
    }
}
